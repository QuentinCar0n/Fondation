use std::ffi::c_void;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::ptr::null_mut;

use windows_sys::Win32::Foundation::{CloseHandle, ERROR_SUCCESS, HANDLE, LocalFree};
use windows_sys::Win32::Security::Authorization::{
    GetNamedSecurityInfoW, SE_FILE_OBJECT, SetNamedSecurityInfoW,
};
use windows_sys::Win32::Security::{
    ACCESS_ALLOWED_ACE, ACL, ACL_REVISION, AddAccessAllowedAceEx, DACL_SECURITY_INFORMATION,
    EqualSid, GetAce, GetLengthSid, GetSecurityDescriptorControl, GetTokenInformation,
    InitializeAcl, PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, SE_DACL_PROTECTED,
    TOKEN_QUERY, TOKEN_USER, TokenUser,
};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};

const CONTAINER_INHERIT_ACE: u32 = 0x2;
const OBJECT_INHERIT_ACE: u32 = 0x1;
const FILE_ALL_ACCESS: u32 = 0x001F_01FF;

pub(crate) fn local_app_data() -> PathBuf {
    std::env::var_os("LOCALAPPDATA")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(dirs::data_local_dir)
        .unwrap_or_else(|| PathBuf::from("."))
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

fn restrict_with(path: &Path, inherit: u32) -> io::Result<()> {
    let sid = current_user_sid()?;
    let size = size_of::<ACL>() + size_of::<ACCESS_ALLOWED_ACE>() + sid.len();
    let mut acl = vec![0u32; size.div_ceil(4)];
    let acl_ptr = acl.as_mut_ptr() as *mut ACL;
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
        let w = wide(path);
        let rc = SetNamedSecurityInfoW(
            w.as_ptr(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            acl_ptr,
            null_mut(),
        );
        if rc != ERROR_SUCCESS {
            return Err(win_err(rc));
        }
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

pub(crate) fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    refuse_symlink(path)?;
    let tmp = crate::secret_file::tmp_path(path);
    let result = (|| {
        let mut f = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        restrict_with(&tmp, 0)?;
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
    refuse_symlink(path)?;
    let inherit = if fs::metadata(path)?.is_dir() {
        CONTAINER_INHERIT_ACE | OBJECT_INHERIT_ACE
    } else {
        0
    };
    restrict_with(path, inherit)
}

/// Reads the DACL of `path`: `(ace_count, first ACE is allow for current user, protected)`.
fn inspect(path: &Path) -> io::Result<(u16, bool, bool)> {
    let me = current_user_sid()?;
    let w = wide(path);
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

#[cfg(test)]
pub(crate) fn ace_count(path: &Path) -> io::Result<u16> {
    inspect(path).map(|(c, _, _)| c)
}
