//! Where things are kept, and how the window talks to the service.
use crate::server::{random, Key};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as URL, Engine};
use std::{fs, io::{self, Read, Write}, os::unix::{fs::{OpenOptionsExt, PermissionsExt}, net::UnixStream}, path::PathBuf, time::Duration};

pub fn folder() -> PathBuf {
    // The login screen's copy, which only an administrator can change.
    if let Some(d) = std::env::var_os("BUBBLE_FOLDER") { return d.into() }
    let base = std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(std::env::var_os("HOME").expect("HOME is set")).join(".config"));
    let d = base.join("bubble");
    fs::create_dir_all(&d).expect("can create the settings folder");
    let _ = fs::set_permissions(&d, fs::Permissions::from_mode(0o700));
    d
}
pub fn socket() -> PathBuf { PathBuf::from(std::env::var_os("XDG_RUNTIME_DIR").expect("XDG_RUNTIME_DIR is set")).join("bubble-host.sock") }

/// This computer's long-term key, readable only by this user.
pub fn identity() -> Key {
    let f = folder().join("identity");
    let read = || fs::read(&f).ok().and_then(|d| Key::try_from(d).ok());
    if let Some(k) = read() { return k }
    let k: Key = random();
    // Whole or not at all, as the window and the service may both be starting.
    let part = folder().join(format!("identity.{}", std::process::id()));
    fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&part).and_then(|mut f| f.write_all(&k)).expect("can save the key");
    let made = fs::hard_link(&part, &f);
    let _ = fs::remove_file(&part);
    if made.is_ok() { k } else { read().unwrap_or_else(|| { fs::write(&f, k).expect("can save the key"); k }) }
}

pub fn hostname() -> String { fs::read_to_string("/etc/hostname").unwrap_or_default().trim().to_string() }

pub fn link(port: u16, name: &str, identity: &Key, addresses: &[String], secret: &Key) -> String {
    let public = crate::noise::public(identity);
    let escape = |t: &str| t.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-._".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect::<String>();
    format!("bubble://pair?n={}&s=linux&a={}&p={}&k={}&x={}", escape(name), addresses.join(","), port, URL.encode(public), URL.encode(secret))
}

/// Asks the running service; words are separated by zero bytes.
pub fn ask(what: &[u8]) -> io::Result<String> {
    let (mut s, mut answer) = (UnixStream::connect(socket())?, String::new());
    s.set_read_timeout(Some(Duration::from_secs(10)))?;
    s.write_all(what)?;
    s.shutdown(std::net::Shutdown::Write)?;
    s.read_to_string(&mut answer)?;
    Ok(answer)
}
