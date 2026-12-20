use super::{Code, Failure, Response, frame, handle};
use rustix::{
    net::{self, AddressFamily, SocketAddrUnix, SocketFlags, SocketType, sockopt},
    process::geteuid,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    env, fs,
    io::{self, ErrorKind},
    os::unix::{
        ffi::OsStrExt,
        fs::{FileTypeExt, MetadataExt},
        net::UnixStream,
    },
    path::{Path, PathBuf},
    time::Instant,
};

pub(super) struct Worktree {
    pub id: String,
    private: PathBuf,
    directory: PathBuf,
}

pub(in crate::runtime) fn umbrella(root: Option<&Path>) -> Result<PathBuf, Failure> {
    let invalid = || Failure::Local(Code::InvalidWorktree, None);
    let find = |root: &Path| {
        let app = root.join("app");
        (app.join("mix.exs").is_file() && app.join("umbrella_apps.exs").is_file()).then_some(app)
    };
    match root {
        Some(path) => find(path),
        None => env::current_dir()
            .ok()
            .and_then(|cwd| cwd.ancestors().find_map(find)),
    }
    .ok_or_else(invalid)?
    .canonicalize()
    .map_err(|_| invalid())
}

impl Worktree {
    pub fn resolve(root: Option<&Path>) -> Result<Self, Failure> {
        let app = umbrella(root)?;
        let digest = format!("{:x}", Sha256::digest(app.as_os_str().as_bytes()));
        let private = PathBuf::from(format!("/tmp/gbr-{}", geteuid().as_raw()));
        let directory = private.join(&digest[..24]);
        Ok(Self {
            id: format!("wt_{digest}"),
            private,
            directory,
        })
    }

    pub fn failure(&self, code: Code) -> Failure {
        Failure::Local(code, Some(self.id.clone()))
    }

    fn check_dirs(&self) -> Result<(), Code> {
        let tmp = fs::symlink_metadata("/tmp").map_err(|_| Code::UnsafeEndpoint)?;
        if !tmp.is_dir() || tmp.uid() != 0 || tmp.mode() & 0o1000 == 0 {
            return Err(Code::UnsafeEndpoint);
        }
        for path in [&self.private, &self.directory] {
            let meta = fs::symlink_metadata(path).map_err(path_error)?;
            if !meta.is_dir() || meta.uid() != geteuid().as_raw() || meta.mode() & 0o7777 != 0o700 {
                return Err(Code::UnsafeEndpoint);
            }
        }
        Ok(())
    }

    pub fn candidates(&self) -> Result<Vec<String>, Code> {
        match self
            .check_dirs()
            .and_then(|_| fs::read_dir(&self.directory).map_err(path_error))
        {
            Err(Code::StaleInstance) => Ok(vec![]),
            Err(code) => Err(code),
            Ok(entries) => {
                let mut ids = Vec::new();
                for (index, entry) in entries.enumerate() {
                    if index == 32 {
                        return Err(Code::DiscoveryLimit);
                    }
                    let file = entry.map_err(|_| Code::UnsafeEndpoint)?.file_name();
                    if let Some(stem) = file.to_str().and_then(|s| s.strip_suffix(".sock"))
                        && handle(stem, "")
                    {
                        ids.push(format!("ri_{stem}"));
                    }
                }
                ids.sort_unstable();
                Ok(ids)
            }
        }
    }

    fn connect(&self, id: &str) -> Result<UnixStream, Code> {
        self.check_dirs()?;
        let path = self.directory.join(format!("{}.sock", &id[3..]));
        let meta = fs::symlink_metadata(&path).map_err(path_error)?;
        if !meta.file_type().is_socket()
            || meta.uid() != geteuid().as_raw()
            || meta.mode() & 0o7777 != 0o600
        {
            return Err(Code::UnsafeEndpoint);
        }
        // A full Linux listen queue can block connect indefinitely on a blocking fd.
        let socket = net::socket_with(
            AddressFamily::UNIX,
            SocketType::STREAM,
            SocketFlags::NONBLOCK | SocketFlags::CLOEXEC,
            None,
        )
        .map_err(|_| Code::Unavailable)?;
        let addr = SocketAddrUnix::new(path).map_err(|_| Code::UnsafeEndpoint)?;
        net::connect(&socket, &addr).map_err(|err| match io::Error::from(err).kind() {
            ErrorKind::WouldBlock => Code::Busy,
            ErrorKind::ConnectionRefused | ErrorKind::NotFound => Code::StaleInstance,
            _ => Code::UnsafeEndpoint,
        })?;
        if sockopt::socket_peercred(&socket)
            .map_err(|_| Code::UnsafeEndpoint)?
            .uid
            != geteuid()
        {
            return Err(Code::UnsafeEndpoint);
        }
        let stream = UnixStream::from(socket);
        stream
            .set_nonblocking(false)
            .map_err(|_| Code::Unavailable)?;
        Ok(stream)
    }

    pub fn request(
        &self,
        id: &str,
        deadline: Instant,
        operation: &str,
        params: Value,
    ) -> Result<Response, Code> {
        frame::remaining(deadline)?;
        if !params.is_object() {
            return Err(Code::InvalidRequest);
        }
        let mut stream = self.connect(id)?;
        let budget = frame::remaining(deadline)?.as_millis().clamp(1, 1000);
        let request = json!({"version":1,"operation":operation,"params":params,"worktree_id":self.id,"runtime_id":id,"budget_ms":budget});
        let envelope = frame::exchange(&mut stream, deadline, &request)?;
        let response = Response::check(envelope, &request)?;
        frame::remaining(deadline)?;
        Ok(response)
    }
}

fn path_error(err: io::Error) -> Code {
    match err.kind() {
        ErrorKind::NotFound => Code::StaleInstance,
        _ => Code::UnsafeEndpoint,
    }
}
