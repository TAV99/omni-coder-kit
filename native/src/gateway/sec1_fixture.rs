//! Compiled, offline MCP double. Its read lock is a deterministic tools/list barrier.
use super::*;
use std::{fs, os::fd::AsRawFd, time::Instant};

pub(super) fn compile(dir: &Path) -> PathBuf {
    let source = dir.join("server.c");
    let binary = dir.join("server");
    fs::write(&source, r#"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
int main(int argc, char **argv) {
    alarm(8);
    char line[32768];
    while (fgets(line, sizeof(line), stdin)) {
        char *id = strstr(line, "\"id\":");
        if (!id) continue;
        int n = atoi(id + 5);
        const char *result = "{\"structuredContent\":{\"called\":true}}";
        if (strstr(line, "initialize"))
            result = "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}}}";
        else if (strstr(line, "tools/list")) {
            if (argc > 1) {
                int fd = open(argv[1], O_RDONLY);
                if (fd < 0) return 31;
                struct flock lock = {.l_type=F_RDLCK,.l_whence=SEEK_SET,.l_start=0,.l_len=1};
                if (fcntl(fd, F_SETLK, &lock)) return 32;
                char gate = '0';
                for (int i=0; i<500 && gate!='1'; i++) {
                    pread(fd, &gate, 1, 0); usleep(10000);
                }
                close(fd);
                if (gate != '1') return 33;
            }
            result = "{\"tools\":[{\"name\":\"lookup\",\"inputSchema\":{\"type\":\"object\"},\"annotations\":{\"readOnlyHint\":true}},{\"name\":\"write\",\"inputSchema\":{\"type\":\"object\"}}]}";
        }
        printf("{\"jsonrpc\":\"2.0\",\"id\":%d,\"result\":%s}\n", n, result);
        fflush(stdout);
    }
    return 0;
}
"#).unwrap();
    let mut cmd = Command::new("/usr/bin/cc");
    cmd.args(["-Wall", "-Wextra", "-Werror"])
        .arg(&source)
        .arg("-o")
        .arg(&binary);
    let (status, _, err) =
        crate::provider::capture_process(cmd, "", &AtomicBool::new(false), Duration::from_secs(20))
            .unwrap();
    assert!(status.success(), "{}", String::from_utf8_lossy(&err));
    binary
}

pub(super) fn await_list(gate: &Path) {
    let file = fs::File::open(gate).unwrap();
    let end = Instant::now() + Duration::from_secs(3);
    loop {
        // SAFETY: zero is a valid initialization for flock; fd remains owned here.
        let mut lock: libc::flock = unsafe { std::mem::zeroed() };
        lock.l_type = libc::F_WRLCK;
        lock.l_whence = libc::SEEK_SET as _;
        lock.l_len = 1;
        // SAFETY: valid descriptor and writable flock pointer.
        assert_eq!(
            unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETLK, &mut lock) },
            0
        );
        if lock.l_type == libc::F_RDLCK {
            return;
        }
        assert!(
            Instant::now() < end,
            "compiled server never reached tools/list"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
}
