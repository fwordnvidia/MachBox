use std::env;
use std::fs;
use std::path::PathBuf;
use std::sync::Arc;

use tokio::net::{TcpListener, UdpSocket};
use tokio::sync::watch;

use machbox_wg_relay::config::RelayConfig;
use machbox_wg_relay::server::RelayServer;

fn next_arg(args: &mut impl Iterator<Item = String>, flag: &str) -> String {
    args.next()
        .unwrap_or_else(|| panic!("missing value after {flag}"))
}

#[tokio::main]
async fn main() {
    let mut args = env::args().skip(1);
    let Some(cmd) = args.next() else {
        eprintln!("Usage:\n  machbox-wg-relay init --endpoint <host:port> [--out-dir <dir>]\n  machbox-wg-relay serve --listen <0.0.0.0:51820> --endpoint <host:51820> [--config relay.json] [--http-bind 0.0.0.0:8080] [--max-peers 4096]");
        std::process::exit(2);
    };

    match cmd.as_str() {
        "init" => {
            let mut endpoint = "127.0.0.1:51820".to_string();
            let mut out_dir = PathBuf::from(".");
            while let Some(a) = args.next() {
                match a.as_str() {
                    "--endpoint" => endpoint = next_arg(&mut args, "--endpoint"),
                    "--out-dir" => out_dir = PathBuf::from(next_arg(&mut args, "--out-dir")),
                    other => panic!("unknown flag: {other}"),
                }
            }
            fs::create_dir_all(&out_dir).expect("create out_dir");
            let mut cfg = RelayConfig::init_new(&endpoint);
            let (_, sample_conf) = cfg
                .provision_ephemeral_peer("iphone-default", 4096)
                .expect("provision default peer");
            let cfg_path = out_dir.join("relay.json");
            let conf_path = out_dir.join("client.conf");
            fs::write(&cfg_path, serde_json::to_string_pretty(&cfg).unwrap()).expect("write relay.json");
            fs::write(&conf_path, &sample_conf).expect("write client.conf");
            println!("Initialized {} and {}", cfg_path.display(), conf_path.display());
            println!("Server PublicKey: {}", cfg.server_public_key);
        }
        "serve" => {
            let mut listen = "0.0.0.0:51820".to_string();
            let mut endpoint: Option<String> = None;
            let mut config_path: Option<PathBuf> = None;
            let mut http_bind: Option<String> = Some("0.0.0.0:8080".to_string());
            let mut max_peers: usize = 4096;

            while let Some(a) = args.next() {
                match a.as_str() {
                    "--listen" => listen = next_arg(&mut args, "--listen"),
                    "--endpoint" => endpoint = Some(next_arg(&mut args, "--endpoint")),
                    "--config" => config_path = Some(PathBuf::from(next_arg(&mut args, "--config"))),
                    "--http-bind" => http_bind = Some(next_arg(&mut args, "--http-bind")),
                    "--no-http" => http_bind = None,
                    "--max-peers" => {
                        max_peers = next_arg(&mut args, "--max-peers").parse().expect("max-peers");
                    }
                    other => panic!("unknown flag: {other}"),
                }
            }

            let mut cfg = if let Some(ref p) = config_path {
                if p.is_file() {
                    let raw = fs::read_to_string(p).expect("read relay config");
                    serde_json::from_str(&raw).expect("parse relay config")
                } else {
                    let ep = endpoint.clone().unwrap_or_else(|| listen.clone());
                    let c = RelayConfig::init_new(ep);
                    fs::write(p, serde_json::to_string_pretty(&c).unwrap()).expect("save relay config");
                    c
                }
            } else {
                RelayConfig::init_new(endpoint.clone().unwrap_or_else(|| listen.clone()))
            };

            if let Some(ref ep) = endpoint {
                cfg.endpoint = ep.clone();
            }

            let server = Arc::new(
                RelayServer::with_config_path(&cfg, max_peers, config_path.clone())
                    .expect("init relay server"),
            );
            let udp = Arc::new(UdpSocket::bind(&listen).await.expect("bind UDP listen socket"));
            println!(
                "machbox-wg-relay listening UDP {} (endpoint {}, server pubkey {})",
                udp.local_addr().unwrap(),
                cfg.endpoint,
                cfg.server_public_key
            );

            let (tx, rx) = watch::channel(false);
            if let Some(http_addr) = http_bind {
                let tcp = TcpListener::bind(&http_addr).await.expect("bind HTTP provisioner");
                println!("machbox-wg-relay HTTP provisioner at http://{}", tcp.local_addr().unwrap());
                let srv_http = Arc::clone(&server);
                let ep_ov = endpoint.clone();
                let rx_http = rx.clone();
                tokio::spawn(async move {
                    let _ = srv_http.run_http_provisioner(tcp, ep_ov, rx_http).await;
                });
            }

            let _keep_tx = tx;
            server.run_udp_loop(udp, rx).await.expect("udp loop");
        }
        other => {
            eprintln!("Unknown subcommand: {other}");
            std::process::exit(2);
        }
    }
}
