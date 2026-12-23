use std::ffi::{OsString, c_void};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::os::windows::io::{AsRawHandle, FromRawHandle};
use std::path::{Path, PathBuf};
use std::ptr::null_mut;

use crate::service::Account;

use windows_sys::Win32::Foundation::{
    CloseHandle, ERROR_SUCCESS, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE, LocalFree,
};
use windows_sys::Win32::Security::Authorization::{
    GetNamedSecurityInfoW, SE_FILE_OBJECT, SetSecurityInfo,
};
use windows_sys::Win32::Security::{
    ACCESS_ALLOWED_ACE, ACL, ACL_REVISION, AddAccessAllowedAceEx, CONTAINER_INHERIT_ACE,
    DACL_SECURITY_INFORMATION, EqualSid, GetAce, GetLengthSid, GetSecurityDescriptorControl,
    GetTokenInformation, InitializeAcl, InitializeSecurityDescriptor, OBJECT_INHERIT_ACE,
    PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, SE_DACL_PROTECTED,
    SECURITY_ATTRIBUTES, SECURITY_DESCRIPTOR, SetSecurityDescriptorControl,
    SetSecurityDescriptorDacl, TOKEN_QUERY, TOKEN_USER, TokenUser,
};
use windows_sys::Win32::Storage::FileSystem::{
    CREATE_NEW, CreateFileW, FILE_ALL_ACCESS, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_NORMAL,
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
    FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, READ_CONTROL, WRITE_DAC,
};
use windows_sys::Win32::System::Com::CoTaskMemFree;
use windows_sys::Win32::System::SystemServices::SECURITY_DESCRIPTOR_REVISION;
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
use windows_sys::Win32::UI::Shell::{FOLDERID_LocalAppData, SHGetKnownFolderPath};

/// `%LOCALAPPDATA%`, else the known folder; an error rather than a cwd-relative guess (a
/// scheduled task starts in `C:\Windows\System32`).
pub(crate) fn local_app_data() -> io::Result<PathBuf> {
    if let Some(v) = std::env::var_os("LOCALAPPDATA").filter(|v| !v.is_empty()) {
        return Ok(PathBuf::from(v));
    }
    known_folder(&FOLDERID_LocalAppData).map_err(|e| {
        io::Error::other(format!(
            "cannot resolve the LocalAppData folder ({e}) and LOCALAPPDATA is unset"
        ))
    })
}

/// The folder `id` of the account this process runs as.
pub(crate) fn known_folder(id: &windows_sys::core::GUID) -> io::Result<PathBuf> {
    // SAFETY: `id` is a valid GUID, `p` an out pointer freed with CoTaskMemFree, and the string
    // it gives ends with a NUL.
    unsafe {
        let mut p: *mut u16 = null_mut();
        let hr = SHGetKnownFolderPath(id, 0, null_mut(), &mut p);
        if hr < 0 || p.is_null() {
            if !p.is_null() {
                CoTaskMemFree(p.cast());
            }
            return Err(io::Error::other(format!("HRESULT {hr:#x}")));
        }
        let mut n = 0;
        while *p.add(n) != 0 {
            n += 1;
        }
        let path = PathBuf::from(OsString::from_wide(std::slice::from_raw_parts(p, n)));
        CoTaskMemFree(p.cast());
        Ok(path)
    }
}

fn wide(p: &Path) -> Vec<u16> {
    p.as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

fn win_err(code: u32) -> io::Error {
    io::Error::from_raw_os_error(code as i32)
}

/// The current token's user SID, as the bytes of the SID itself.
fn current_user_sid() -> io::Result<Vec<u8>> {
    // SAFETY: the token is checked and closed; the buffer has the size the system asked for, is
    // aligned for TOKEN_USER, and outlives the SID copied out of it.
    unsafe {
        let mut token: HANDLE = null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut len = 0u32;
        GetTokenInformation(token, TokenUser, null_mut(), 0, &mut len);
        // u64 backing keeps the TOKEN_USER buffer aligned.
        let mut buf = vec![0u64; (len as usize).div_ceil(8).max(1)];
        let ok = GetTokenInformation(token, TokenUser, buf.as_mut_ptr().cast(), len, &mut len);
        let err = io::Error::last_os_error();
        CloseHandle(token);
        if ok == 0 {
            return Err(err);
        }
        let tu = &*(buf.as_ptr() as *const TOKEN_USER);
        let sid = tu.User.Sid;
        let n = GetLengthSid(sid) as usize;
        Ok(std::slice::from_raw_parts(sid as *const u8, n).to_vec())
    }
}

/// The account of this process's token: its SID (`current_user_sid`) looked up by name.
pub(crate) fn current_account() -> io::Result<Account> {
    let sid = current_user_sid()?;
    Ok(Account {
        name: account_name(&sid)?,
        sid: sid_text(&sid),
        service: is_service_sid(&sid),
    })
}

/// `DOMAIN\name` of a SID (the name alone for one without a domain).
fn account_name(sid: &[u8]) -> io::Result<String> {
    use windows_sys::Win32::Security::{LookupAccountSidW, SID_NAME_USE};
    let mut name = vec![0u16; 256];
    let mut domain = vec![0u16; 256];
    loop {
        let (mut n, mut d) = (name.len() as u32, domain.len() as u32);
        let mut kind: SID_NAME_USE = 0;
        // SAFETY: `sid` is a valid SID; the buffers hold `n` and `d` characters.
        let ok = unsafe {
            LookupAccountSidW(
                std::ptr::null(),
                sid.as_ptr() as *mut c_void,
                name.as_mut_ptr(),
                &mut n,
                domain.as_mut_ptr(),
                &mut d,
                &mut kind,
            )
        };
        if ok != 0 {
            let name = String::from_utf16_lossy(&name[..n as usize]);
            let domain = String::from_utf16_lossy(&domain[..d as usize]);
            return Ok(if domain.is_empty() {
                name
            } else {
                format!(r"{domain}\{name}")
            });
        }
        let err = io::Error::last_os_error();
        // ERROR_INSUFFICIENT_BUFFER: `n` and `d` now hold the sizes needed.
        if err.raw_os_error() != Some(122)
            || (n as usize <= name.len() && d as usize <= domain.len())
        {
            return Err(err);
        }
        name.resize(n as usize + 1, 0);
        domain.resize(d as usize + 1, 0);
    }
}

/// Whether `sid` is the text of a SID that names no account any more. Only this PC answers for its
/// own accounts: Windows says the same of a domain or Entra account that it cannot reach now.
pub(crate) fn is_deleted_account(sid: &str) -> bool {
    use windows_sys::Win32::Foundation::ERROR_NONE_MAPPED;
    let of_this_pc = local_accounts_sid()
        .and_then(|pc| sid.strip_prefix(&pc)?.strip_prefix('-'))
        .is_some_and(|rid| !rid.contains('-'));
    if !of_this_pc {
        return false;
    }
    sid_from_text(sid)
        .and_then(|sid| account_name(&sid).err())
        .is_some_and(|e| e.raw_os_error() == Some(ERROR_NONE_MAPPED as i32))
}

/// `S-1-5-21-a-b-c`, what the SID of every local account of this PC starts with.
pub(crate) fn local_accounts_sid() -> Option<String> {
    use windows_sys::Win32::Security::{LookupAccountNameW, SID_NAME_USE, SidTypeDomain};
    let pc: Vec<u16> = std::env::var("COMPUTERNAME")
        .ok()?
        .encode_utf16()
        .chain([0])
        .collect();
    // SECURITY_MAX_SID_SIZE is 68 bytes; a domain name takes 256 characters at most.
    let (mut sid, mut domain) = (vec![0u8; 68], vec![0u16; 256]);
    let (mut n, mut d) = (sid.len() as u32, domain.len() as u32);
    let mut kind: SID_NAME_USE = 0;
    // SAFETY: `pc` ends with a NUL; the buffers hold `n` bytes and `d` characters.
    let ok = unsafe {
        LookupAccountNameW(
            std::ptr::null(),
            pc.as_ptr(),
            sid.as_mut_ptr() as *mut c_void,
            &mut n,
            domain.as_mut_ptr(),
            &mut d,
            &mut kind,
        )
    };
    (ok != 0 && kind == SidTypeDomain).then(|| sid_text(&sid))
}

/// The bytes of a SID written `S-1-...`.
fn sid_from_text(text: &str) -> Option<Vec<u8>> {
    let mut parts = text.strip_prefix("S-1-")?.split('-');
    let authority: u64 = parts.next()?.parse().ok()?;
    let subs: Vec<u32> = parts.map(|p| p.parse().ok()).collect::<Option<_>>()?;
    let count = u8::try_from(subs.len()).ok().filter(|n| *n <= 15)?;
    let mut sid = vec![1, count];
    sid.extend_from_slice(&authority.to_be_bytes()[2..]);
    subs.iter().for_each(|s| sid.extend(s.to_le_bytes()));
    Some(sid)
}

/// `S-1-5-...`, the form `icacls` takes after a `*`.
fn sid_text(sid: &[u8]) -> String {
    let sub = |i: usize| {
        let at = 8 + 4 * i;
        sid.get(at..at + 4)
            .map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    };
    let authority = sid
        .get(2..8)
        .map_or(0, |b| b.iter().fold(0u64, |a, x| (a << 8) | u64::from(*x)));
    let mut out = format!("S-1-{authority}");
    let count = sid.get(1).copied().unwrap_or(0);
    for part in (0..usize::from(count)).filter_map(sub) {
        out.push_str(&format!("-{part}"));
    }
    out
}

/// S-1-5-18 (SYSTEM), S-1-5-19 (LocalService) or S-1-5-20 (NetworkService), from the SID bytes:
/// revision 1, one sub-authority, authority 5 (NT), sub-authority 18, 19 or 20.
pub(crate) fn is_service_sid(sid: &[u8]) -> bool {
    sid.len() == 12
        && sid[0] == 1
        && sid[1] == 1
        && sid[2..8] == [0, 0, 0, 0, 0, 5]
        && matches!(
            u32::from_le_bytes([sid[8], sid[9], sid[10], sid[11]]),
            18..=20
        )
}

/// `C:\Windows\System32` (GetSystemDirectoryW): system tools are started by absolute path.
pub(crate) fn system_dir() -> io::Result<PathBuf> {
    use windows_sys::Win32::System::SystemInformation::GetSystemDirectoryW;
    let mut buf = vec![0u16; 260];
    loop {
        // SAFETY: `buf` holds `buf.len()` characters.
        let n = unsafe { GetSystemDirectoryW(buf.as_mut_ptr(), buf.len() as u32) } as usize;
        if n == 0 {
            return Err(io::Error::last_os_error());
        }
        if n < buf.len() {
            return Ok(PathBuf::from(OsString::from_wide(&buf[..n])));
        }
        buf.resize(n + 1, 0);
    }
}

/// A one-ACE ACL (full control for the current user, with the given inheritance flags).
/// `u32` backing keeps it aligned.
fn owner_only_acl(inherit: u32) -> io::Result<Vec<u32>> {
    let sid = current_user_sid()?;
    let size = size_of::<ACL>() + size_of::<ACCESS_ALLOWED_ACE>() + sid.len();
    let mut acl = vec![0u32; size.div_ceil(4)];
    let acl_ptr = acl.as_mut_ptr() as *mut ACL;
    // SAFETY: the buffer is aligned and holds the ACL, one entry and its SID, as the size given
    // says; the SID is a valid one of this token.
    unsafe {
        if InitializeAcl(acl_ptr, (acl.len() * 4) as u32, ACL_REVISION) == 0 {
            return Err(io::Error::last_os_error());
        }
        if AddAccessAllowedAceEx(
            acl_ptr,
            ACL_REVISION,
            inherit,
            FILE_ALL_ACCESS,
            sid.as_ptr() as *mut c_void,
        ) == 0
        {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(acl)
}

/// Opens `path` without following a reparse point (symlink, junction): the handle is the
/// object that gets restricted, so a swap after the check cannot redirect the change.
/// Returns the handle and whether it is a directory.
fn open_no_follow(path: &Path) -> io::Result<(File, bool)> {
    let f = OpenOptions::new()
        .access_mode(READ_CONTROL | WRITE_DAC)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
        .open(path)?;
    let attrs = f.metadata()?.file_attributes();
    if attrs & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("refusing to follow symlink {}", path.display()),
        ));
    }
    Ok((f, attrs & FILE_ATTRIBUTE_DIRECTORY != 0))
}

fn restrict_handle(f: &File, inherit: u32) -> io::Result<()> {
    let mut acl = owner_only_acl(inherit)?;
    // SAFETY: the handle is open for the call, and `acl` is a whole ACL that outlives it.
    let rc = unsafe {
        SetSecurityInfo(
            f.as_raw_handle() as HANDLE,
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            acl.as_mut_ptr() as *mut ACL,
            null_mut(),
        )
    };
    if rc != ERROR_SUCCESS {
        return Err(win_err(rc));
    }
    Ok(())
}

fn refuse_symlink(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.file_type().is_symlink() => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("refusing to follow symlink {}", path.display()),
        )),
        Ok(_) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

/// Creates `path` (it must not exist) already owner-only: the protected one-ACE DACL is in
/// the creation call, and no sharing is allowed, so there is no moment where the file is
/// reachable by anyone else.
fn create_private_new(path: &Path) -> io::Result<File> {
    let acl = owner_only_acl(0)?;
    // SAFETY: the descriptor, the ACL it points to and the NUL-terminated name outlive the call;
    // the handle is checked, then owned by the `File` alone.
    unsafe {
        let mut sd: SECURITY_DESCRIPTOR = std::mem::zeroed();
        let psd = &mut sd as *mut SECURITY_DESCRIPTOR as PSECURITY_DESCRIPTOR;
        if InitializeSecurityDescriptor(psd, SECURITY_DESCRIPTOR_REVISION) == 0
            || SetSecurityDescriptorDacl(psd, 1, acl.as_ptr() as *const ACL, 0) == 0
            || SetSecurityDescriptorControl(psd, SE_DACL_PROTECTED, SE_DACL_PROTECTED) == 0
        {
            return Err(io::Error::last_os_error());
        }
        let sa = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: psd,
            bInheritHandle: 0,
        };
        let w = wide(path);
        let h = CreateFileW(
            w.as_ptr(),
            GENERIC_WRITE | READ_CONTROL,
            0,
            &sa,
            CREATE_NEW,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
            null_mut(),
        );
        if h == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        Ok(File::from_raw_handle(h as _))
    }
}

pub(crate) fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    refuse_symlink(path)?;
    let tmp = crate::secret_file::tmp_path(path);
    let result = (|| {
        let mut f = create_private_new(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        drop(f);
        refuse_symlink(path)?;
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

pub(crate) fn ensure_private_dir(path: &Path) -> io::Result<()> {
    refuse_symlink(path)?;
    fs::create_dir_all(path)?;
    restrict(path)
}

pub(crate) fn restrict(path: &Path) -> io::Result<()> {
    let (f, is_dir) = open_no_follow(path)?;
    let inherit = if is_dir {
        CONTAINER_INHERIT_ACE | OBJECT_INHERIT_ACE
    } else {
        0
    };
    restrict_handle(&f, inherit)
}

/// The bytes of a SID the system gave.
///
/// # Safety
/// `sid` points to a valid SID.
unsafe fn sid_bytes(sid: *mut c_void) -> Vec<u8> {
    // SAFETY: a valid SID is `GetLengthSid` bytes long.
    unsafe { std::slice::from_raw_parts(sid as *const u8, GetLengthSid(sid) as usize).to_vec() }
}

/// Whether what `sid` may do on a file is no concern: this account, SYSTEM, the Administrators
/// group and the services of Windows (`NT SERVICE\TrustedInstaller`), which reach every file
/// anyway, and the placeholders for the owner (`CREATOR OWNER`, `OWNER RIGHTS`), judged as the
/// owner.
fn is_trusted_sid(sid: &[u8], me: &[u8]) -> bool {
    sid == me
        || matches!(
            sid_text(sid).as_str(),
            "S-1-5-18" | "S-1-5-32-544" | "S-1-3-0" | "S-1-3-4"
        )
        || sid_text(sid).starts_with("S-1-5-80-")
}

/// What accounts other than the user (and those that reach every file) may do with a path.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Others {
    /// The owner, when it is another ordinary account: it can give itself any right.
    pub(crate) owner: Option<Vec<u8>>,
    /// Who can change it, or what is put in it.
    pub(crate) write: Vec<Vec<u8>>,
    /// Who can only read it.
    pub(crate) read: Vec<Vec<u8>>,
}

impl Others {
    /// Names for a message; `S-1-...` for an account that no longer exists.
    pub(crate) fn names(sids: &[Vec<u8>]) -> String {
        sids.iter()
            .map(|s| account_name(s).unwrap_or_else(|_| sid_text(s)))
            .collect::<Vec<_>>()
            .join(", ")
    }

    pub(crate) fn sid_texts(&self) -> Vec<String> {
        self.write
            .iter()
            .chain(&self.read)
            .map(|s| sid_text(s))
            .collect()
    }
}

/// Whether the volume of `path` keeps permissions (`FILE_PERSISTENT_ACLS`).
pub(crate) fn keeps_permissions(path: &Path) -> io::Result<bool> {
    use windows_sys::Win32::Storage::FileSystem::{GetVolumeInformationW, GetVolumePathNameW};
    use windows_sys::Win32::System::SystemServices::FILE_PERSISTENT_ACLS;
    let name = wide(path);
    // The folder a volume is mounted on is never longer than the path.
    let mut root = vec![0u16; name.len() + 8];
    let mut flags = 0u32;
    // SAFETY: both strings end with a NUL, `root` has the length given, and the answers not asked
    // for are null.
    let ok = unsafe {
        GetVolumePathNameW(name.as_ptr(), root.as_mut_ptr(), root.len() as u32) != 0
            && GetVolumeInformationW(
                root.as_ptr(),
                null_mut(),
                0,
                null_mut(),
                null_mut(),
                &mut flags,
                null_mut(),
                0,
            ) != 0
    };
    if !ok {
        return Err(io::Error::last_os_error());
    }
    Ok(flags & FILE_PERSISTENT_ACLS != 0)
}

/// Reads owner and DACL of `path`. An entry that only what is created inside inherits counts
/// too: the files of a folder get it. A deny entry is not weighed (it can only make the answer
/// too strict).
pub(crate) fn others_on(path: &Path) -> io::Result<Others> {
    use windows_sys::Win32::Foundation::{GENERIC_ALL, GENERIC_READ};
    use windows_sys::Win32::Security::OWNER_SECURITY_INFORMATION;
    use windows_sys::Win32::Storage::FileSystem::{
        DELETE, FILE_APPEND_DATA, FILE_DELETE_CHILD, FILE_READ_DATA, FILE_WRITE_DATA, WRITE_OWNER,
    };
    const WRITES: u32 = FILE_WRITE_DATA
        | FILE_APPEND_DATA
        | FILE_DELETE_CHILD
        | DELETE
        | WRITE_DAC
        | WRITE_OWNER
        | GENERIC_WRITE
        | GENERIC_ALL;
    let me = current_user_sid()?;
    let w = wide(path);
    let mut out = Others::default();
    // SAFETY: out pointers of GetNamedSecurityInfoW point into `sd`, freed at the end; each ACE
    // read is inside the DACL it comes from.
    unsafe {
        let mut owner: *mut c_void = null_mut();
        let mut dacl: *mut ACL = null_mut();
        let mut sd: PSECURITY_DESCRIPTOR = null_mut();
        let rc = GetNamedSecurityInfoW(
            w.as_ptr(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner,
            null_mut(),
            &mut dacl,
            null_mut(),
            &mut sd,
        );
        if rc != ERROR_SUCCESS {
            return Err(win_err(rc));
        }
        if !owner.is_null() {
            let sid = sid_bytes(owner);
            out.owner = (!is_trusted_sid(&sid, &me)).then_some(sid);
        }
        if dacl.is_null() {
            // No DACL (FAT, or removed): everyone, S-1-1-0.
            out.write.push(vec![1, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0]);
        } else {
            for i in 0..u32::from((*dacl).AceCount) {
                let mut ace: *mut c_void = null_mut();
                if GetAce(dacl, i, &mut ace) == 0 {
                    continue;
                }
                let a = &*(ace as *const ACCESS_ALLOWED_ACE);
                // ACCESS_ALLOWED_ACE_TYPE and ACCESS_ALLOWED_CALLBACK_ACE_TYPE, same start.
                if !matches!(a.Header.AceType, 0 | 9) {
                    continue;
                }
                let sid = sid_bytes(std::ptr::addr_of!(a.SidStart) as *mut c_void);
                if is_trusted_sid(&sid, &me) {
                    continue;
                }
                let list = if a.Mask & WRITES != 0 {
                    &mut out.write
                } else if a.Mask & (FILE_READ_DATA | GENERIC_READ) != 0 {
                    &mut out.read
                } else {
                    continue;
                };
                if !list.contains(&sid) {
                    list.push(sid);
                }
            }
        }
        LocalFree(sd);
    }
    out.read.retain(|s| !out.write.contains(s));
    Ok(out)
}

/// [`write_private`] for a file that must not exist: complete and private when it appears, and
/// `AlreadyExists` when another one is there.
pub(crate) fn create_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    use windows_sys::Win32::Storage::FileSystem::{MOVEFILE_WRITE_THROUGH, MoveFileExW};
    let tmp = crate::secret_file::tmp_path(path);
    let result = (|| {
        let mut f = create_private_new(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        drop(f);
        let (from, to) = (wide(&tmp), wide(path));
        // SAFETY: two NUL-terminated strings that outlive the call. Without
        // MOVEFILE_REPLACE_EXISTING an existing target is an error.
        if unsafe { MoveFileExW(from.as_ptr(), to.as_ptr(), MOVEFILE_WRITE_THROUGH) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

/// Reads the DACL of `path`: `(ace_count, first ACE is allow for current user, protected)`.
fn inspect(path: &Path) -> io::Result<(u16, bool, bool)> {
    let me = current_user_sid()?;
    let w = wide(path);
    // SAFETY: the DACL points into `sd`, freed at the end; the entry read is inside that DACL, and
    // its SID is compared before `sd` goes.
    unsafe {
        let mut dacl: *mut ACL = null_mut();
        let mut sd: PSECURITY_DESCRIPTOR = null_mut();
        let rc = GetNamedSecurityInfoW(
            w.as_ptr(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            &mut dacl,
            null_mut(),
            &mut sd,
        );
        if rc != ERROR_SUCCESS {
            return Err(win_err(rc));
        }
        let mut control = 0u16;
        let mut rev = 0u32;
        GetSecurityDescriptorControl(sd, &mut control, &mut rev);
        let protected = control & SE_DACL_PROTECTED != 0;
        let (count, mine) = if dacl.is_null() {
            (u16::MAX, false)
        } else {
            let count = (*dacl).AceCount;
            let mut mine = false;
            if count >= 1 {
                let mut ace: *mut c_void = null_mut();
                if GetAce(dacl, 0, &mut ace) != 0 {
                    let a = &*(ace as *const ACCESS_ALLOWED_ACE);
                    let sid = std::ptr::addr_of!(a.SidStart) as *mut c_void;
                    // ACCESS_ALLOWED_ACE_TYPE is 0.
                    mine = a.Header.AceType == 0 && EqualSid(sid, me.as_ptr() as *mut c_void) != 0;
                }
            }
            (count, mine)
        };
        LocalFree(sd);
        Ok((count, mine, protected))
    }
}

pub(crate) fn is_private(path: &Path) -> io::Result<bool> {
    if fs::symlink_metadata(path)?.file_type().is_symlink() {
        return Ok(false);
    }
    let (count, mine, protected) = inspect(path)?;
    Ok(count == 1 && mine && protected)
}

/// Creates the folder `dst` as a junction to the existing folder `src`.
pub(crate) fn make_junction(src: &Path, dst: &Path) -> io::Result<()> {
    use windows_sys::Win32::System::IO::DeviceIoControl;
    use windows_sys::Win32::System::Ioctl::FSCTL_SET_REPARSE_POINT;

    const IO_REPARSE_TAG_MOUNT_POINT: u32 = 0xA000_0003;
    let abs = fs::canonicalize(src)?;
    let abs = abs.to_string_lossy();
    let abs = abs.strip_prefix(r"\\?\").unwrap_or(&abs);
    if abs.starts_with("UNC\\") {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "junction to a network path",
        ));
    }
    let sub: Vec<u16> = format!(r"\??\{abs}").encode_utf16().collect();
    let print: Vec<u16> = abs.encode_utf16().collect();
    let sub_bytes = sub.len() * 2;
    let print_bytes = print.len() * 2;
    let data_len = 8 + sub_bytes + 2 + print_bytes + 2;
    if data_len > 16 * 1024 - 8 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "path too long for a junction",
        ));
    }
    // Every size fits in a u16 once the 16 KiB cap holds.
    let sub_len = sub_bytes as u16;
    let print_len = print_bytes as u16;
    let mut buf: Vec<u8> = Vec::with_capacity(8 + data_len);
    buf.extend_from_slice(&IO_REPARSE_TAG_MOUNT_POINT.to_le_bytes());
    buf.extend_from_slice(&(data_len as u16).to_le_bytes());
    buf.extend_from_slice(&0u16.to_le_bytes());
    buf.extend_from_slice(&0u16.to_le_bytes()); // substitute name offset
    buf.extend_from_slice(&sub_len.to_le_bytes());
    buf.extend_from_slice(&(sub_len + 2).to_le_bytes()); // print name offset
    buf.extend_from_slice(&print_len.to_le_bytes());
    for u in sub.iter().chain(&[0u16]).chain(&print).chain(&[0u16]) {
        buf.extend_from_slice(&u.to_le_bytes());
    }

    fs::create_dir(dst)?;
    let result = (|| {
        let dir = OpenOptions::new()
            .write(true)
            .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
            .open(dst)?;
        let mut returned = 0u32;
        // SAFETY: the handle is open for the call and `buf` is a complete reparse buffer.
        let ok = unsafe {
            DeviceIoControl(
                dir.as_raw_handle() as HANDLE,
                FSCTL_SET_REPARSE_POINT,
                buf.as_ptr().cast(),
                buf.len() as u32,
                null_mut(),
                0,
                &mut returned,
                null_mut(),
            )
        };
        if ok == 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(())
        }
    })();
    if result.is_err() {
        let _ = fs::remove_dir(dst);
    }
    result
}

/// Gives `path` the DACL `sddl` (a test's folder as another program made it).
#[cfg(test)]
pub(crate) fn set_sddl(path: &Path, sddl: &str) {
    let out = std::process::Command::new(
        system_dir()
            .unwrap()
            .join(r"WindowsPowerShell\v1.0\powershell.exe"),
    )
    .args(["-NoProfile", "-NonInteractive", "-Command"])
    .arg(format!(
        "$i = Get-Item -LiteralPath '{}'; $a = $i.GetAccessControl('Access'); $a.SetSecurityDescriptorSddlForm('{sddl}', 'Access'); $i.SetAccessControl($a)",
        path.display()
    ))
    .output()
    .unwrap();
    assert!(out.status.success(), "{out:?}");
}

#[cfg(test)]
pub(crate) fn ace_count(path: &Path) -> io::Result<u16> {
    inspect(path).map(|(c, _, _)| c)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{OnCi, skip};

    #[test]
    fn temp_file_is_private_before_any_byte_is_written() {
        let tmp = tempfile::tempdir().unwrap();
        let p = tmp.path().join("t");
        let mut f = create_private_new(&p).unwrap();
        // Nothing written yet: the DACL must already be the protected owner-only one.
        assert_eq!(fs::metadata(&p).unwrap().len(), 0);
        assert!(is_private(&p).unwrap());
        assert_eq!(ace_count(&p).unwrap(), 1);
        // And nobody can open it for reading meanwhile (no sharing).
        assert!(File::open(&p).is_err());
        f.write_all(b"secret").unwrap();
    }

    #[test]
    fn create_private_new_refuses_existing() {
        let tmp = tempfile::tempdir().unwrap();
        let p = tmp.path().join("t");
        fs::write(&p, b"x").unwrap();
        assert!(create_private_new(&p).is_err());
    }

    #[test]
    fn restrict_refuses_symlink_on_the_handle() {
        let tmp = tempfile::tempdir().unwrap();
        let target = tmp.path().join("target");
        fs::write(&target, b"x").unwrap();
        let link = tmp.path().join("link");
        if std::os::windows::fs::symlink_file(&target, &link).is_err() {
            skip(OnCi::Has, "this account may not make a symlink");
            return;
        }
        assert!(restrict(&link).is_err());
    }

    #[test]
    fn local_app_data_resolves() {
        assert!(local_app_data().unwrap().is_absolute());
    }

    #[test]
    fn service_sids_are_recognized() {
        let sid = |sub: &[u32]| {
            let mut b = vec![1, sub.len() as u8, 0, 0, 0, 0, 0, 5];
            for s in sub {
                b.extend_from_slice(&s.to_le_bytes());
            }
            b
        };
        assert!(is_service_sid(&sid(&[18])), "SYSTEM");
        assert!(is_service_sid(&sid(&[19])), "LocalService");
        assert!(is_service_sid(&sid(&[20])), "NetworkService");
        assert!(!is_service_sid(&sid(&[21, 1, 2, 3, 1001])), "a user");
        assert!(!is_service_sid(&sid(&[32, 544])), "Administrators");
    }

    #[test]
    fn current_account_comes_from_the_token() {
        let a = current_account().unwrap();
        assert!(a.name.contains('\\'), "{a:?}");
        assert_eq!(a.service, is_service_sid(&current_user_sid().unwrap()));
        // SYSTEM's profile environment can say anything: the token decides.
        if a.service {
            assert!(
                a.name.ends_with(r"\SYSTEM") || a.name.contains("SERVICE"),
                "{a:?}"
            );
        }
    }

    #[test]
    fn system_dir_holds_schtasks() {
        assert!(system_dir().unwrap().join("schtasks.exe").is_file());
    }
}
