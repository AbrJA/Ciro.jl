// Minimal HTTP/1.1 load generator for profiling (close and keep-alive).
// oha is convenient for general benchmarks but its client CPU saturates at
// ~100k conn/s in Connection: close on a 4-core cpuset, masking server
// differences; this generator keeps a tiny per-thread loop instead.
//
// Build: rustc -O benchmarks/http_loadgen.rs -o /tmp/http_loadgen
// Run:   taskset -c 4-7,12-15 /tmp/http_loadgen --port 18080 \
//            --mode close|keepalive --threads 256 --duration 3
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

fn find_headers_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n").map(|p| p + 4)
}

fn content_length(head: &[u8]) -> usize {
    let s = std::str::from_utf8(head).unwrap_or("");
    for line in s.split("\r\n") {
        if let Some((k, v)) = line.split_once(':') {
            if k.eq_ignore_ascii_case("content-length") {
                return v.trim().parse().unwrap_or(0);
            }
        }
    }
    0
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut port: u16 = 18080;
    let mut threads: usize = 64;
    let mut secs: f64 = 3.0;
    let mut path = String::from("/user/42");
    let mut keepalive = false;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--port" => { port = args[i + 1].parse().unwrap(); i += 2; }
            "--threads" => { threads = args[i + 1].parse().unwrap(); i += 2; }
            "--duration" => { secs = args[i + 1].parse().unwrap(); i += 2; }
            "--path" => { path = args[i + 1].clone(); i += 2; }
            "--mode" => {
                keepalive = match args[i + 1].as_str() {
                    "keepalive" | "keep" | "keep-alive" => true,
                    "close" => false,
                    what => panic!("unknown mode {}", what),
                };
                i += 2;
            }
            _ => panic!("unknown arg {}", args[i]),
        }
    }
    let stop = Arc::new(AtomicBool::new(false));
    let count = Arc::new(AtomicU64::new(0));
    let conn_hdr = if keepalive { "keep-alive" } else { "close" };
    let req = format!(
        "GET {} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: {}\r\n\r\n",
        path, conn_hdr
    )
    .into_bytes();
    let mut handles = Vec::new();
    for _ in 0..threads {
        let stop = stop.clone();
        let count = count.clone();
        let req = req.clone();
        handles.push(thread::spawn(move || {
            let addr = format!("127.0.0.1:{}", port);
            let mut total = 0u64;
            if !keepalive {
                let mut buf = [0u8; 512];
                while !stop.load(Ordering::Relaxed) {
                    if let Ok(mut s) = TcpStream::connect(&addr) {
                        let _ = s.set_nodelay(true);
                        if s.write_all(&req).is_ok() {
                            loop {
                                match s.read(&mut buf) {
                                    Ok(0) => break,
                                    Ok(_) => continue,
                                    Err(_) => break,
                                }
                            }
                        }
                        total += 1;
                    }
                }
            } else {
                let mut tmp = [0u8; 1024];
                while !stop.load(Ordering::Relaxed) {
                    let mut s = match TcpStream::connect(&addr) {
                        Ok(s) => s,
                        Err(_) => continue,
                    };
                    let _ = s.set_nodelay(true);
                    let mut buf: Vec<u8> = Vec::with_capacity(1024);
                    while !stop.load(Ordering::Relaxed) {
                        if s.write_all(&req).is_err() {
                            break;
                        }
                        let mut head_end = find_headers_end(&buf).unwrap_or(0);
                        while head_end == 0 {
                            match s.read(&mut tmp) {
                                Ok(0) => break,
                                Ok(n) => {
                                    buf.extend_from_slice(&tmp[..n]);
                                    head_end = find_headers_end(&buf).unwrap_or(0);
                                }
                                Err(_) => break,
                            }
                        }
                        if head_end == 0 {
                            break;
                        }
                        let cl = content_length(&buf[..head_end]);
                        let need = head_end + cl;
                        while buf.len() < need {
                            match s.read(&mut tmp) {
                                Ok(0) => break,
                                Ok(n) => buf.extend_from_slice(&tmp[..n]),
                                Err(_) => break,
                            }
                        }
                        if buf.len() < need {
                            break;
                        }
                        buf.drain(..need);
                        total += 1;
                    }
                }
            }
            count.fetch_add(total, Ordering::Relaxed);
        }));
    }
    let t0 = Instant::now();
    thread::sleep(Duration::from_secs_f64(secs));
    stop.store(true, Ordering::Relaxed);
    for h in handles {
        let _ = h.join();
    }
    let dt = t0.elapsed().as_secs_f64();
    let n = count.load(Ordering::Relaxed);
    println!("requests={} duration={:.3} rps={:.0}", n, dt, n as f64 / dt);
}
