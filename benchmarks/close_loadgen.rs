// Minimal keep-alive-close load generator for Connection: close profiling.
// oha is convenient for general benchmarks but its client CPU saturates at
// ~100k conn/s on a 4-core cpuset, masking server differences.
//
// Build: rustc -O benchmarks/close_loadgen.rs -o /tmp/close_loadgen
// Run:   taskset -c 4-7,12-15 /tmp/close_loadgen --port 18080 \
//            --threads 256 --duration 3
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut port: u16 = 18080;
    let mut threads: usize = 64;
    let mut secs: f64 = 3.0;
    let mut path = String::from("/user/42");
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--port" => { port = args[i + 1].parse().unwrap(); i += 2; }
            "--threads" => { threads = args[i + 1].parse().unwrap(); i += 2; }
            "--duration" => { secs = args[i + 1].parse().unwrap(); i += 2; }
            "--path" => { path = args[i + 1].clone(); i += 2; }
            _ => panic!("unknown arg {}", args[i]),
        }
    }
    let stop = Arc::new(AtomicBool::new(false));
    let count = Arc::new(AtomicU64::new(0));
    let req = format!(
        "GET {} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        path
    )
    .into_bytes();
    let mut handles = Vec::new();
    for _ in 0..threads {
        let stop = stop.clone();
        let count = count.clone();
        let req = req.clone();
        handles.push(thread::spawn(move || {
            let addr = format!("127.0.0.1:{}", port);
            let mut buf = [0u8; 512];
            let mut local = 0u64;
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
                    local += 1;
                }
            }
            count.fetch_add(local, Ordering::Relaxed);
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
