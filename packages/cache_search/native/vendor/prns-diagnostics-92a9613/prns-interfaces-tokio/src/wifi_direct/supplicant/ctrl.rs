use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};

use tokio::net::UnixDatagram;

const REPLY_CAPACITY: usize = 8192;

static CLIENT_SEQUENCE: AtomicU32 = AtomicU32::new(0);

#[derive(Debug)]
pub enum WpaCtrlError {
    Bind(io::Error),
    Connect(io::Error),
    Send(io::Error),
    Receive(io::Error),
    AttachRejected,
}

pub struct WpaEvent {
    pub name: String,
    pub payload: String,
}

impl WpaEvent {
    fn parse(datagram: &[u8]) -> Option<Self> {
        let text = std::str::from_utf8(datagram).ok()?;
        let after_level = text.strip_prefix('<')?.split_once('>')?.1.trim_end();
        let (name, payload) = match after_level.split_once(' ') {
            Some((name, payload)) => (name.to_owned(), payload.to_owned()),
            None => (after_level.to_owned(), String::new()),
        };
        Some(Self { name, payload })
    }
}

fn client_socket_path(role: &str) -> PathBuf {
    let sequence = CLIENT_SEQUENCE.fetch_add(1, Ordering::Relaxed);
    let mut path = std::env::temp_dir();
    path.push(format!("prns-wpa-{role}-{}-{sequence}", std::process::id()));
    path
}

fn recover_sockets(root: &Path, role: &str) {
    use std::os::unix::fs::FileTypeExt;
    let prefix = format!("prns-wpa-{role}-");
    for entry in std::fs::read_dir(root).into_iter().flatten().flatten() {
        if !entry.file_type().is_ok_and(|kind| kind.is_socket()) { continue; }
        let name = entry.file_name().to_string_lossy().into_owned();
        let Some((pid, sequence)) = name.strip_prefix(&prefix).and_then(|token| token.split_once('-')) else { continue };
        if sequence.is_empty() || !sequence.bytes().all(|b| b.is_ascii_digit()) { continue; }
        if pid.parse::<u32>().is_ok_and(cache_temp::process_gone) {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

struct SocketPath(PathBuf, bool);
impl Drop for SocketPath {
    fn drop(&mut self) {
        if self.1 { let _ = std::fs::remove_file(&self.0); }
    }
}

fn bound_to(ctrl_socket: &Path, role: &str) -> Result<(UnixDatagram, PathBuf), WpaCtrlError> {
    recover_sockets(&std::env::temp_dir(), role);
    let local = client_socket_path(role);
    let _ = std::fs::remove_file(&local);
    let mut cleanup = SocketPath(local.clone(), true);
    let socket = UnixDatagram::bind(&local).map_err(WpaCtrlError::Bind)?;
    socket.connect(ctrl_socket).map_err(WpaCtrlError::Connect)?;
    cleanup.1 = false;
    Ok((socket, local))
}

pub struct WpaCommand {
    socket: UnixDatagram,
    local: PathBuf,
}

impl WpaCommand {
    pub fn open(ctrl_socket: &Path) -> Result<Self, WpaCtrlError> {
        let (socket, local) = bound_to(ctrl_socket, "cmd")?;
        Ok(Self { socket, local })
    }

    pub async fn request(&self, command: &str) -> Result<String, WpaCtrlError> {
        self.socket
            .send(command.as_bytes())
            .await
            .map_err(WpaCtrlError::Send)?;
        let mut buffer = [0u8; REPLY_CAPACITY];
        loop {
            let read = self
                .socket
                .recv(&mut buffer)
                .await
                .map_err(WpaCtrlError::Receive)?;
            if buffer.first() == Some(&b'<') {
                continue;
            }
            return Ok(String::from_utf8_lossy(&buffer[..read])
                .trim_end()
                .to_owned());
        }
    }
}

impl Drop for WpaCommand {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.local);
    }
}

pub struct WpaMonitor {
    socket: UnixDatagram,
    local: PathBuf,
}

impl WpaMonitor {
    pub async fn open(ctrl_socket: &Path) -> Result<Self, WpaCtrlError> {
        let (socket, local) = bound_to(ctrl_socket, "mon")?;
        let mut cleanup = SocketPath(local.clone(), true);
        socket.send(b"ATTACH").await.map_err(WpaCtrlError::Send)?;
        let mut buffer = [0u8; 16];
        let read = socket
            .recv(&mut buffer)
            .await
            .map_err(WpaCtrlError::Receive)?;
        if buffer[..read].trim_ascii_end() != b"OK" {
            return Err(WpaCtrlError::AttachRejected);
        }
        cleanup.1 = false;
        Ok(Self { socket, local })
    }

    pub async fn next_event(&self) -> Result<WpaEvent, WpaCtrlError> {
        let mut buffer = [0u8; REPLY_CAPACITY];
        loop {
            let read = self
                .socket
                .recv(&mut buffer)
                .await
                .map_err(WpaCtrlError::Receive)?;
            if let Some(event) = WpaEvent::parse(&buffer[..read]) {
                return Ok(event);
            }
        }
    }
}

impl Drop for WpaMonitor {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.local);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dead_process_socket_paths_are_recovered_without_removing_live_endpoints_or_files() {
        let root = std::env::temp_dir().join(format!("prns-socket-recovery-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let old = root.join("prns-wpa-cmd-2147483647-1");
        let live = root.join(format!("prns-wpa-cmd-{}-1", std::process::id()));
        let user_file = root.join("prns-wpa-cmd-2147483647-2");
        let _old_socket = std::os::unix::net::UnixDatagram::bind(&old).unwrap();
        let _live_socket = std::os::unix::net::UnixDatagram::bind(&live).unwrap();
        std::fs::write(&user_file, b"ordinary file").unwrap();
        recover_sockets(&root, "cmd");
        assert!(!old.exists());
        assert!(live.exists() && user_file.exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn a_failed_connect_removes_its_own_bound_socket_path() {
        let role = "failed-connect-test";
        assert!(bound_to(Path::new("/nonexistent/prns-test-control"), role).is_err());
        let prefix = format!("prns-wpa-{role}-{}-", std::process::id());
        assert!(std::fs::read_dir(std::env::temp_dir()).unwrap().flatten()
            .all(|entry| !entry.file_name().to_string_lossy().starts_with(&prefix)));
    }

    #[test]
    fn an_event_strips_its_priority_level_and_splits_name_from_payload() {
        let event = WpaEvent::parse(b"<3>P2P-DEVICE-FOUND 42:00:00:00:00:00 name='Prns'\n")
            .expect("a well-formed event parses");
        assert_eq!(event.name, "P2P-DEVICE-FOUND");
        assert_eq!(event.payload, "42:00:00:00:00:00 name='Prns'");
    }

    #[test]
    fn a_bare_event_has_an_empty_payload() {
        let event = WpaEvent::parse(b"<3>P2P-FIND-STOPPED\n").expect("parses");
        assert_eq!(event.name, "P2P-FIND-STOPPED");
        assert_eq!(event.payload, "");
    }

    #[test]
    fn a_reply_without_a_priority_level_is_not_an_event() {
        assert!(WpaEvent::parse(b"OK\n").is_none());
        assert!(WpaEvent::parse(b"DIRECT-45\n").is_none());
    }
}
