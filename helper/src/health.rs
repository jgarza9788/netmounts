//! Is a mounted share still answering? Looking at a dead share freezes whoever looks, beyond
//! even SIGKILL, and a process with one frozen thread never exits. So nothing here touches a
//! share from this process: a child does it, or the kernel's own view of the connection is read.

use super::*;
use std::net::{IpAddr, SocketAddr, ToSocketAddrs};

#[derive(PartialEq, Clone, Copy, Debug)]
pub enum Alive {
    Yes,
    /// The connection is gone for good.
    Dead,
    /// No answer yet; it may still recover by itself.
    Hanging,
}

/// Ask a FUSE folder for its details, in a child. A dead mount fails with ENOTCONN, or hangs.
/// The child holds a lock as its stdin: while an earlier one is still frozen the answer is known,
/// so checking every few seconds doesn't pile up processes that can't be killed.
pub fn alive(path: &Path, wait: Duration) -> Alive {
    let end = Instant::now() + wait;
    let dir = wanted::run_dir();
    let _ = private_dir(&dir);
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let lock = fs::OpenOptions::new().create(true).truncate(false).write(true).open(dir.join(format!("probe-{name}.lock")));
    if let Ok(f) = &lock {
        // Another mountsctl may be checking right now: that takes a moment, not the whole wait.
        while matches!(f.try_lock(), Err(fs::TryLockError::WouldBlock)) {
            if Instant::now() > end {
                return Alive::Hanging;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    let child = Command::new("stat").args(["-c", "%s %Y", "--"]).arg(path)
        .env("LC_ALL", "C").env_remove("LANGUAGE")
        .stdin(lock.map_or_else(|_| Stdio::null(), Stdio::from)).stdout(Stdio::null()).stderr(Stdio::piped())
        .spawn();
    let Ok(mut child) = child else { return Alive::Yes };
    loop {
        match child.try_wait() {
            Ok(None) if Instant::now() > end => {
                let _ = child.kill(); // works once the share answers or is detached
                return Alive::Hanging;
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(10)),
            _ => break,
        }
    }
    let mut said = String::new();
    let _ = child.stderr.take().map(|mut e| e.read_to_string(&mut said));
    if said.contains("Transport endpoint is not connected") { Alive::Dead } else { Alive::Yes }
}

/// Count entries of `dir` (up to MAX_ENTRIES), giving up after `deadline`.
pub fn count(dir: &Path, deadline: Duration) -> Option<usize> {
    let script = r#"cd -- "$1" && [ -r . ] && ls -1AUq | head -n "$2" | wc -l"#;
    let o = run("sh", &sv(&["-c", script, "sh", &dir.to_string_lossy(), &MAX_ENTRIES.to_string()]), None, deadline.as_secs());
    if o.ok { o.stdout.trim().parse().ok() } else { None }
}

/// A connection of GVfs whose data the server has stopped acknowledging.
#[derive(Debug, PartialEq)]
pub struct Frozen {
    peer: SocketAddr,
    /// Command line of the process that holds it.
    args: Vec<String>,
}

/// This many repeats without any answer take over 6 seconds, longer than a hiccup.
const REPEATS: u32 = 5;

/// (peer, process ids) from a line of `ss -tnpiOH`, if that connection is frozen. "backoff" also
/// counts while a busy server asks for a pause, but then no data is waiting ("unacked").
fn frozen_line(line: &str) -> Option<(SocketAddr, Vec<u32>)> {
    let f: Vec<&str> = line.split_whitespace().collect();
    let number = |key: &str| f.iter().find_map(|w| w.strip_prefix(key)?.parse::<u32>().ok()).unwrap_or(0);
    if f.first() != Some(&"ESTAB") || number("unacked:") == 0 || number("backoff:") < REPEATS {
        return None;
    }
    let (ip, port) = f.get(4)?.rsplit_once(':')?;
    let ip: IpAddr = ip.trim_matches(['[', ']']).split('%').next()?.parse().ok()?;
    let pids = line.split("pid=").skip(1).filter_map(|s| s.split(|c: char| !c.is_ascii_digit()).next()?.parse().ok()).collect();
    Some((SocketAddr::new(ip.to_canonical(), port.parse().ok()?), pids))
}

/// GVfs connections that are frozen right now. Sends nothing to any server.
pub fn frozen_connections() -> Vec<Frozen> {
    run("ss", &sv(&["-tnpiOH"]), None, 3).stdout.lines()
        .filter_map(frozen_line)
        .flat_map(|(peer, pids)| pids.into_iter().map(move |pid| (peer, pid)))
        .filter_map(|(peer, pid)| {
            let raw = fs::read(format!("/proc/{pid}/cmdline")).ok()?;
            let args: Vec<String> = raw.split(|b| *b == 0).map(|a| String::from_utf8_lossy(a).into_owned()).collect();
            args.iter().any(|a| a.contains("gvfsd-")).then_some(Frozen { peer, args })
        })
        .collect()
}

/// Is this the connection that `c` is mounted through?
pub fn belongs_to(f: &Frozen, c: &Connection) -> bool {
    if c.backend != "gio" || (c.port.is_some() || c.protocol != "sftp") && f.peer.port() != net::port_of(c) {
        return false;
    }
    if c.protocol == "sftp" {
        // gvfsd-sftp runs ssh with the host as it was given, which may be an alias from ~/.ssh/config.
        let user = f.args.iter().position(|a| a == "-l").and_then(|i| f.args.get(i + 1));
        return f.args.iter().any(|a| a.contains("gvfsd-sftp"))
            && f.args.iter().skip(1).any(|a| a.eq_ignore_ascii_case(&c.host))
            && (c.user.is_empty() || user.is_none_or(|u| *u == c.user));
    }
    if !f.args[0].ends_with(&format!("gvfsd-{}", c.protocol)) {
        return false;
    }
    if let Ok(ip) = c.host.parse::<IpAddr>() {
        return ip == f.peer.ip();
    }
    let target = (c.host.clone(), 0u16);
    bounded(Duration::from_secs(1), move || target.to_socket_addrs().ok().map(|a| a.map(|s| s.ip()).collect::<Vec<_>>()))
        .is_some_and(|ips| ips.contains(&f.peer.ip()))
}

#[cfg(test)]
mod tests {
    use super::*;

    const LINE: &str = "ESTAB 0 220 10.0.0.5%wlan0:53454 10.0.0.9:22 users:((\"ssh\",pid=6778,fd=3)) cubic rto:120000 backoff:9 mss:1448 unacked:3 lost:1";

    fn conn(protocol: &str, host: &str) -> Connection {
        Connection { protocol: protocol.into(), host: host.into(), user: "jo".into(), backend: "gio".into(), ..Default::default() }
    }

    #[test]
    fn only_unanswered_data_counts_as_frozen() {
        assert_eq!(frozen_line(LINE), Some(("10.0.0.9:22".parse().unwrap(), vec![6778])));
        assert_eq!(frozen_line(&LINE.replace("backoff:9", "backoff:2")), None, "a hiccup");
        assert_eq!(frozen_line(&LINE.replace("unacked:3 ", "")), None, "the server asked for a pause");
        assert_eq!(frozen_line(&LINE.replace("ESTAB", "FIN-WAIT-1")), None);
        let v6 = LINE.replace("10.0.0.9:22", "[::ffff:10.0.0.9]:445");
        assert_eq!(frozen_line(&v6).unwrap().0, "10.0.0.9:445".parse().unwrap());
        assert_eq!(frozen_line(""), None);
    }

    #[test]
    fn a_frozen_connection_is_matched_to_its_share() {
        let ssh = Frozen { peer: "10.0.0.9:22".parse().unwrap(), args: sv(&["ssh", "-oControlPath=/run/user/1/gvfsd-sftp/%C", "-l", "jo", "-s", "nas", "sftp"]) };
        assert!(belongs_to(&ssh, &conn("sftp", "NAS")));
        assert!(!belongs_to(&ssh, &conn("sftp", "nas2")));
        assert!(!belongs_to(&ssh, &Connection { user: "root".into(), ..conn("sftp", "nas") }));
        assert!(!belongs_to(&ssh, &Connection { port: Some(2222), ..conn("sftp", "nas") }));
        assert!(!belongs_to(&ssh, &Connection { backend: "sshfs".into(), ..conn("sftp", "nas") }));
        let smb = Frozen { peer: "10.0.0.9:445".parse().unwrap(), args: sv(&["/usr/libexec/gvfsd-smb", "--spawner"]) };
        assert!(belongs_to(&smb, &conn("smb", "10.0.0.9")));
        assert!(!belongs_to(&smb, &conn("smb", "10.0.0.8")));
        assert!(!belongs_to(&smb, &conn("nfs", "10.0.0.9")));
    }

    #[test]
    fn a_normal_or_missing_folder_is_not_frozen() {
        assert_eq!(alive(Path::new("/"), Duration::from_secs(2)), Alive::Yes);
        assert_eq!(alive(Path::new("/no/such/folder"), Duration::from_secs(2)), Alive::Yes);
    }

    #[test]
    fn folders_are_counted() {
        let d = private_temp_dir("count").unwrap();
        assert_eq!(count(&d, Duration::from_secs(3)), Some(0));
        for n in ["a", ".hidden", "two\nlines"] { fs::write(d.join(n), "").unwrap(); }
        assert_eq!(count(&d, Duration::from_secs(3)), Some(3));
        let _ = fs::remove_dir_all(&d);
        assert_eq!(count(&d, Duration::from_secs(3)), None);
    }
}
