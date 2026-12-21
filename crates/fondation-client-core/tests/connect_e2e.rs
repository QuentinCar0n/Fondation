//! Fondation Connect end to end against the live account service: sign-up by e-mail code on a
//! `@fondation-test.invalid` address (the code is read from `GET /v1/test/mailbox`, nothing is
//! sent), enrolment of an in-process test daemon (the proof of
//! `services/account/infra/README.md`), approval of the client's device, `attach_via_connect`,
//! then `refresh_shell()` returns the daemon's projects through the relay.
//!
//! Ignored by default. Needs `FONDATION_E2E_ACCOUNT_URL` and `FONDATION_E2E_MAIL_TEST_KEY`
//! (the key comes from the secret store, never from the repository, and is never printed):
//!
//! `cargo test -p fondation-client-core --test connect_e2e -- --ignored`
//!
//! Side effects on the shared service are kept to one test account, one machine and one extra
//! device, named `client-core-e2e-<random>`. The machine is deregistered and the device revoked
//! at the end, also when the test fails. The account itself has no delete route and stays.

mod support;

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use ed25519_dalek::{Signer, SigningKey};
use fondation_client_core::{
    ClientEvent, ClientObserver, FondationClient, LogLevel, Logger, SecureStore,
};
use serde_json::{Value, json};
use support::fake_connect::{b64, device_cert, device_id, host_cert, pop, sha, unb64};

#[derive(Default)]
struct MemStore(Mutex<HashMap<String, String>>);
impl SecureStore for MemStore {
    fn get(&self, k: String) -> Option<String> {
        self.0.lock().unwrap().get(&k).cloned()
    }
    fn set(&self, k: String, v: String) {
        self.0.lock().unwrap().insert(k, v);
    }
    fn remove(&self, k: String) {
        self.0.lock().unwrap().remove(&k);
    }
}
struct NoObs;
impl ClientObserver for NoObs {
    fn on_event(&self, _: ClientEvent) {}
}
struct NoLog;
impl Logger for NoLog {
    fn log(&self, _: LogLevel, _: String) {}
}

/// The "Mac": the first device of the account, therefore its root. Signs for the others.
struct Mac {
    sign: SigningKey,
    noise: snow::Keypair,
}

impl Mac {
    fn new() -> Self {
        Self {
            sign: SigningKey::from_bytes(&rand::random()),
            noise: snow::Builder::new("Noise_IK_25519_ChaChaPoly_SHA256".parse().unwrap())
                .generate_keypair()
                .unwrap(),
        }
    }
    fn pub_sign(&self) -> [u8; 32] {
        self.sign.verifying_key().to_bytes()
    }
    fn id(&self) -> String {
        device_id(&self.pub_sign())
    }
    fn payload(&self, credential: &str, name: &str) -> Value {
        let id = self.id();
        let pop_sig = self
            .sign
            .sign(&pop("signin", &id, &sha(credential.as_bytes())));
        let root = self
            .sign
            .sign(&device_cert(&id, &self.noise.public, &self.pub_sign(), &id));
        json!({
            "name": name, "platform": "linux",
            "noise_pub": b64(&self.noise.public), "sign_pub": b64(&self.pub_sign()),
            "pop_sig": b64(&pop_sig.to_bytes()), "root_cert_sig": b64(&root.to_bytes()),
        })
    }
}

/// Plain account-service calls of the test itself. Errors never carry a URL or a header.
struct Api {
    http: reqwest::Client,
    base: String,
}

impl Api {
    async fn call(
        &self,
        method: reqwest::Method,
        path: &str,
        token: Option<&str>,
        body: Option<Value>,
    ) -> Result<(u16, Value), String> {
        let mut req = self.http.request(method, format!("{}/{path}", self.base));
        if let Some(t) = token {
            req = req.bearer_auth(t);
        }
        if let Some(b) = body {
            req = req.json(&b);
        }
        let resp = req.send().await.map_err(|e| e.without_url().to_string())?;
        let status = resp.status().as_u16();
        let v = resp.json::<Value>().await.unwrap_or(Value::Null);
        Ok((status, v))
    }
}

/// First run of 8 digits in the mail, with an optional space in the middle.
fn code_in(text: &str) -> Option<String> {
    let chars: Vec<char> = text.chars().collect();
    for i in 0..chars.len() {
        let mut digits = String::new();
        let mut j = i;
        while j < chars.len() && digits.len() < 8 {
            if chars[j].is_ascii_digit() {
                digits.push(chars[j]);
            } else if chars[j] == ' ' && digits.len() == 4 {
            } else {
                break;
            }
            j += 1;
        }
        let before_ok = i == 0 || !chars[i - 1].is_ascii_digit();
        let after_ok = j >= chars.len() || !chars[j].is_ascii_digit();
        if digits.len() == 8 && before_ok && after_ok {
            return Some(digits);
        }
    }
    None
}

async fn mailbox_code(api: &Api, key: &str, email: &str, not: Option<&str>) -> String {
    for _ in 0..20 {
        tokio::time::sleep(Duration::from_millis(300)).await;
        let (status, v) = api
            .call(
                reqwest::Method::GET,
                &format!("v1/test/mailbox?email={email}"),
                Some(key),
                None,
            )
            .await
            .expect("mailbox reachable");
        assert!(
            status == 200 || status == 404,
            "BLOCKED: GET /v1/test/mailbox answered {status}"
        );
        if let Some(code) = v["text"].as_str().and_then(code_in)
            && Some(code.as_str()) != not
        {
            return code;
        }
    }
    panic!("no sign-in code reached the test mailbox");
}

/// Cleans up what the API lets a client clean up, also when the test panics.
struct Cleanup {
    base: String,
    mac_token: Arc<Mutex<Option<String>>>,
    host_id: Arc<Mutex<Option<String>>>,
    device_id: Arc<Mutex<Option<String>>>,
    mac: Arc<Mac>,
}

impl Drop for Cleanup {
    fn drop(&mut self) {
        let (base, mac) = (self.base.clone(), Arc::clone(&self.mac));
        let token = self.mac_token.lock().unwrap().clone();
        let host = self.host_id.lock().unwrap().clone();
        let device = self.device_id.lock().unwrap().clone();
        let Some(token) = token else { return };
        let _ = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async move {
                let api = Api {
                    http: reqwest::Client::builder()
                        .timeout(Duration::from_secs(15))
                        .build()
                        .unwrap(),
                    base,
                };
                if let Some(h) = host {
                    let _ = api
                        .call(
                            reqwest::Method::DELETE,
                            &format!("v1/hosts/{h}"),
                            Some(&token),
                            None,
                        )
                        .await;
                }
                if let Some(d) = device {
                    let at = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap()
                        .as_secs() as i64;
                    let msg = format!(
                        "fondation-revoke/1\ntarget:{d}\nissuer:{}\nat:{at}",
                        mac.id()
                    );
                    let sig = mac.sign.sign(msg.as_bytes());
                    let _ = api
                        .call(
                            reqwest::Method::POST,
                            &format!("v1/devices/{d}/revoke"),
                            Some(&token),
                            Some(json!({"revocation_sig": b64(&sig.to_bytes()), "at": at})),
                        )
                        .await;
                }
                let _ = api
                    .call(reqwest::Method::POST, "v1/auth/logout", Some(&token), None)
                    .await;
            });
        })
        .join();
    }
}

async fn free_port() -> SocketAddr {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    l.local_addr().unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs FONDATION_E2E_ACCOUNT_URL and FONDATION_E2E_MAIL_TEST_KEY (live account service)"]
async fn client_reaches_a_daemon_through_the_live_relay() {
    let (Ok(account_url), Ok(mail_key)) = (
        std::env::var("FONDATION_E2E_ACCOUNT_URL"),
        std::env::var("FONDATION_E2E_MAIL_TEST_KEY"),
    ) else {
        eprintln!("FONDATION_E2E_ACCOUNT_URL / FONDATION_E2E_MAIL_TEST_KEY not set: skipped");
        return;
    };
    let account_url = account_url.trim_end_matches('/').to_string();
    // The mail test key goes to this URL: https, or this machine. Checked before it is read.
    let parsed = reqwest::Url::parse(&account_url).expect("FONDATION_E2E_ACCOUNT_URL is a URL");
    let local = matches!(
        parsed.host_str(),
        Some("localhost" | "127.0.0.1" | "::1" | "[::1]")
    );
    assert!(
        parsed.scheme() == "https" || (parsed.scheme() == "http" && local),
        "FONDATION_E2E_ACCOUNT_URL must be https (or a local http service): the test key is sent to it"
    );
    let api = Api {
        http: reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(20))
            .build()
            .unwrap(),
        base: account_url.clone(),
    };
    let tag: String = (0..6)
        .map(|_| format!("{:x}", rand::random::<u8>() % 16))
        .collect();
    let name = format!("client-core-e2e-{tag}");
    let email = format!("{name}@fondation-test.invalid");

    // 1. The "Mac" signs up by code and becomes the account root.
    let mac = Arc::new(Mac::new());
    let cleanup = Cleanup {
        base: account_url.clone(),
        mac_token: Arc::default(),
        host_id: Arc::default(),
        device_id: Arc::default(),
        mac: Arc::clone(&mac),
    };
    let (st, _) = api
        .call(
            reqwest::Method::POST,
            "v1/auth/email/start",
            None,
            Some(json!({"email": email})),
        )
        .await
        .unwrap();
    assert!(
        st == 200 || st == 202,
        "BLOCKED: POST /v1/auth/email/start answered {st}"
    );
    let code = mailbox_code(&api, &mail_key, &email, None).await;
    let (st, mac_session) = api
        .call(
            reqwest::Method::POST,
            "v1/auth/email/verify",
            None,
            Some(json!({"email": email, "code": code,
                        "device": mac.payload(&format!("{email}:{code}"), &format!("{name}-mac"))})),
        )
        .await
        .unwrap();
    assert_eq!(st, 200, "BLOCKED: POST /v1/auth/email/verify answered {st}");
    assert_eq!(mac_session["device_status"], "approved");
    let mac_token = mac_session["access_token"].as_str().unwrap().to_string();
    *cleanup.mac_token.lock().unwrap() = Some(mac_token.clone());

    // 2. An in-process daemon, enrolled the way the Apple proof does it.
    let dir = tempfile::tempdir().unwrap();
    let daemon_addr = free_port().await;
    let identity =
        fondation_auth::HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(fondation_store::FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(fondation_auth::AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(fondation_providers::ProviderRegistry::default());
    reg.register(Arc::new(fondation_providers::ReplayAdapter::new("replay")));
    let rt =
        fondation_remote::FondationRuntime::new(identity, store, assets, reg, daemon_addr.port());
    let api_token = fondation_remote::local_guard::ensure_token(rt.store.data_dir()).unwrap();
    {
        let rt = Arc::clone(&rt);
        tokio::spawn(async move {
            let _ = fondation_remote::serve_http(rt, daemon_addr).await;
        });
    }
    let daemon = format!("http://{daemon_addr}");
    let local = reqwest::Client::new();
    let mut up = false;
    for _ in 0..50 {
        if local
            .get(format!("{daemon}/api/cloud/status"))
            .bearer_auth(&api_token)
            .send()
            .await
            .is_ok()
        {
            up = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(up, "the test daemon did not start");

    let project_root = dir.path().join("project");
    std::fs::create_dir(&project_root).unwrap();
    let r = local
        .post(format!("{daemon}/api/dispatch"))
        .bearer_auth(&api_token)
        .json(&json!({
            "idempotency_key": format!("k_00000000-0000-4000-8000-{:012x}", rand::random::<u64>() >> 16),
            "command": {"type": "create_project", "project_id": "p-e2e", "name": name,
                        "root_path": project_root.to_string_lossy()}
        }))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success());

    let mut ident: Value = local
        .get(format!("{daemon}/api/cloud/identity"))
        .query(&[("purpose", "enroll"), ("bound", mac.id().as_str())])
        .bearer_auth(&api_token)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let hid = ident["host_id"].as_str().unwrap().to_string();
    let h_noise = unb64(ident["noise_pub"].as_str().unwrap());
    let h_sign = unb64(ident["sign_pub"].as_str().unwrap());
    ident.as_object_mut().unwrap().remove("host_id");
    ident.as_object_mut().unwrap().remove("code");
    ident["name"] = json!(name);
    ident["cert_sig"] = json!(b64(&mac
        .sign
        .sign(&host_cert(&hid, &h_noise, &h_sign, &mac.id()))
        .to_bytes()));
    let (st, enrolled) = api
        .call(
            reqwest::Method::POST,
            "v1/hosts/enroll",
            Some(&mac_token),
            Some(ident),
        )
        .await
        .unwrap();
    assert_eq!(st, 200, "BLOCKED: POST /v1/hosts/enroll answered {st}");
    *cleanup.host_id.lock().unwrap() = Some(hid.clone());
    let link = local
        .post(format!("{daemon}/api/cloud/link"))
        .bearer_auth(&api_token)
        .json(&json!({
            "account_url": account_url, "host_token": enrolled["host_token"],
            "root_device_id": mac.id(), "root_sign_pub": b64(&mac.pub_sign()),
        }))
        .send()
        .await
        .unwrap();
    assert_eq!(link.status().as_u16(), 200, "the daemon refused to link");
    let mut online = false;
    for _ in 0..60 {
        tokio::time::sleep(Duration::from_millis(250)).await;
        let st: Value = local
            .get(format!("{daemon}/api/cloud/status"))
            .bearer_auth(&api_token)
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        if st["relay"] == "online" {
            online = true;
            break;
        }
    }
    assert!(online, "the daemon did not reach the relay");

    // 3. The client under test: sign in by code, get approved by the root.
    let client_dir = tempfile::tempdir().unwrap();
    let store = Arc::new(MemStore::default());
    let client = FondationClient::new(
        client_dir.path().to_string_lossy().into_owned(),
        store.clone(),
        Arc::new(NoObs),
        Arc::new(NoLog),
    )
    .unwrap();
    client
        .account_request_code(account_url.clone(), email.clone())
        .await
        .unwrap();
    let code2 = mailbox_code(&api, &mail_key, &email, Some(&code)).await;
    client
        .account_sign_in_with_code(
            account_url.clone(),
            email.clone(),
            code2,
            Some(format!("{name}-client")),
        )
        .await
        .unwrap();
    // The device is registered from here on: have it revoked at the end whatever happens next.
    let session: Value =
        serde_json::from_str(&store.get("account_session".into()).unwrap()).unwrap();
    *cleanup.device_id.lock().unwrap() = session["device_id"].as_str().map(str::to_string);
    for key in ["account_session", "device_key"] {
        assert!(store.get(key.into()).is_some(), "{key} was not stored");
    }
    let (_, devs) = api
        .call(reqwest::Method::GET, "v1/devices", Some(&mac_token), None)
        .await
        .unwrap();
    let pending = devs["devices"]
        .as_array()
        .unwrap()
        .iter()
        .find(|d| d["status"] == "pending")
        .expect("the client's device is pending")
        .clone();
    let cid = pending["id"].as_str().unwrap().to_string();
    assert_eq!(client.account_device_id().as_deref(), Some(cid.as_str()));
    *cleanup.device_id.lock().unwrap() = Some(cid.clone());
    let cert = mac.sign.sign(&device_cert(
        &cid,
        &unb64(pending["noise_pub"].as_str().unwrap()),
        &unb64(pending["sign_pub"].as_str().unwrap()),
        &mac.id(),
    ));
    let (st, _) = api
        .call(
            reqwest::Method::POST,
            &format!("v1/devices/{cid}/approve"),
            Some(&mac_token),
            Some(json!({"cert_sig": b64(&cert.to_bytes())})),
        )
        .await
        .unwrap();
    assert_eq!(st, 200, "BLOCKED: approving the device answered {st}");

    // 4. Machines, attach through the relay, projects of the daemon.
    let machines = client.account_machines().await.unwrap();
    let mine = machines
        .iter()
        .find(|m| m.id == hid)
        .expect("the enrolled machine is listed");
    assert_eq!(mine.name, name);
    assert!(
        store.get("device_cert".into()).is_some(),
        "the device certificate was kept"
    );
    client.attach_via_connect(hid.clone()).await.unwrap();
    client.refresh_shell().await.unwrap();
    let shell = client.shell().unwrap();
    assert!(
        shell.projects.iter().any(|p| p.name == name),
        "the daemon's project is visible through the relay"
    );
    drop(cleanup);
}
