//! Live chain probe: home feed -> series detail -> playback door, with a
//! freshly registered device. Prints the shape of every hop so a broken hop is
//! obvious instead of hiding behind an empty body.
//!
//! ```text
//! cargo test --manifest-path rust/Cargo.toml --test live_chain_probe -- --ignored --nocapture --test-threads=1
//! ```

mod common;

use common::TempDir;
use fqapi_core::device::DevicePool;
use fqapi_core::endpoints::Params;
use fqapi_core::sign::v5::{sign_playback_v5, sign_playback_v5_get, V5Identity};
use fqapi_core::upstream::http::HttpTransport;
use serde_json::Value;
use std::io::Write;

const HOST_A: &str = "https://api5-normal-sinfonlinea.fqnovel.com";
const HOST_B: &str = "https://api5-normal-sinfonlineb.fqnovel.com";

fn pairs(items: &[(&str, &str)]) -> Params {
    Params::from_pairs(
        items
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect(),
    )
}

fn collect(key: &str, value: &Value, out: &mut Vec<String>) {
    match value {
        Value::Object(map) => {
            for (k, v) in map {
                if k == key {
                    if let Some(s) = v.as_str() {
                        if !s.is_empty() {
                            out.push(s.to_string());
                        }
                    }
                    if let Some(n) = v.as_i64() {
                        out.push(n.to_string());
                    }
                }
                collect(key, v, out);
            }
        }
        Value::Array(items) => {
            for item in items {
                collect(key, item, out);
            }
        }
        _ => {}
    }
}

fn body_for(video_id: &str) -> Vec<u8> {
    let value = serde_json::json!({
        "biz_param": {
            "detail_page_version": 0,
            "device_level": 1,
            "disable_digg_stat": false,
            "disable_video_relate_book": false,
            "need_all_video_definition": true,
            "need_mp4_align": false,
            "use_os_player": false,
            "use_server_dns": false,
            "video_platform": 1024,
        },
        "mixed_video_id_map": { "1004": [video_id] },
        "dr_scene": "player",
    });
    let plain = serde_json::to_vec(&value).unwrap();
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    encoder.write_all(&plain).unwrap();
    encoder.finish().unwrap()
}

#[tokio::test]
#[ignore = "hits the live fanqie upstream"]
async fn live_chain() {
    let dir = TempDir::new("live-chain-pool");
    std::fs::create_dir_all(dir.join("config")).unwrap();
    let pool_path = dir.join("config/device_pool.json");
    let pool = DevicePool::new(&pool_path).await.expect("pool");
    pool.refill(1).await.expect("register");
    let raw_pool = std::fs::read_to_string(&pool_path).unwrap();
    let dev = pool.get().await.expect("device");
    let cdid = if dev.cdid.is_empty() {
        dev.openudid.clone()
    } else {
        dev.cdid.clone()
    };
    println!("[reg] device_id={} cdid={}", dev.device_id, cdid);

    let dir2 = TempDir::new("live-chain-srv");
    let srv = common::build_server(&dir2, None, &[], &[], &raw_pool).await;

    // 1) home feed, short-drama tab
    let feed = srv
        .handler("homepage_recommend")
        .expect("homepage_recommend");
    let home = feed(
        &srv.ctx,
        &pairs(&[("tab_type", "8"), ("tab_index", "2"), ("offset", "0")]),
    )
    .await
    .expect("home feed");
    let mut series_ids = Vec::new();
    collect("series_id", &home, &mut series_ids);
    series_ids.dedup();
    println!(
        "[home] series ids: {:?}",
        &series_ids.iter().take(5).collect::<Vec<_>>()
    );
    let home_text = serde_json::to_string(&home).unwrap_or_default();
    std::fs::write("/tmp/fq_chain_home.json", &home_text).ok();

    let detail = srv.handler("video_detail").expect("video_detail");
    let mut working_series: Option<String> = None;
    for series_id in series_ids.iter().take(3) {
        match detail(&srv.ctx, &pairs(&[("series_id", series_id.as_str())])).await {
            Ok(value) => {
                let text = serde_json::to_string(&value).unwrap_or_default();
                let mut vids = Vec::new();
                collect("video_id", &value, &mut vids);
                if vids.is_empty() {
                    collect("vid", &value, &mut vids);
                }
                vids.dedup();
                println!(
                    "[detail {series_id}] len={} video_id_count={} head={}",
                    text.len(),
                    vids.len(),
                    value.get("code").map(|c| c.to_string()).unwrap_or_default()
                );
                std::fs::write(
                    format!(
                        "/tmp/fq_chain_detail_{}.json",
                        series_ids.iter().position(|x| x == series_id).unwrap_or(0)
                    ),
                    &text,
                )
                .ok();
                if !vids.is_empty() {
                    std::fs::write("/tmp/fq_chain_detail.json", &text).ok();
                    std::fs::write("/tmp/fq_chain_vid.txt", &vids[0]).ok();
                    working_series = Some(series_id.clone());
                    println!(
                        "[detail] first vids {:?}",
                        &vids.iter().take(5).collect::<Vec<_>>()
                    );
                    break;
                }
            }
            Err(error) => println!("[detail {series_id}] ERR {error:?}"),
        }
    }
    let Some(series_id) = working_series else {
        println!("[detail] no series produced video ids");
        return;
    };
    let vid = std::fs::read_to_string("/tmp/fq_chain_vid.txt").unwrap();
    let vid = vid.trim();
    println!("[chain] series={series_id} vid={vid}");

    // 2) doors
    let http = HttpTransport::new(20).expect("transport");
    let identity = V5Identity {
        device_id: &dev.device_id,
        install_id: &dev.install_id,
        cdid: &cdid,
    };
    let body = body_for(vid);
    let post_doors = [
        (
            format!("{HOST_A}/novel/player/multi_video_model/player/v1"),
            "v5",
        ),
        (
            format!("{HOST_A}/novel/player/multi_video_model/player/v1/"),
            "v5-slash",
        ),
        (format!("{HOST_A}/novel/player/video_model/v1/"), "model-a"),
    ];
    for (url, tag) in post_doors {
        match sign_playback_v5(&url, &body, &identity) {
            Ok(signed) => match http
                .request(
                    "POST",
                    &signed.url,
                    &signed.headers,
                    Some(body.clone()),
                    None,
                )
                .await
            {
                Ok(resp) => {
                    let text = String::from_utf8_lossy(&resp.body).to_string();
                    let head: String = text.chars().take(300).collect();
                    println!(
                        "[{tag}] status={} len={} body={head}",
                        resp.status,
                        resp.body.len()
                    );
                    if !resp.body.is_empty() {
                        std::fs::write(format!("/tmp/fq_door_{tag}.json"), &resp.body).ok();
                    }
                }
                Err(error) => println!("[{tag}] transport {error:?}"),
            },
            Err(error) => println!("[{tag}] sign {error}"),
        }
    }

    let tab = format!("{HOST_B}/reading/bookapi/video_tab/multi_video_model/v1/");
    match sign_playback_v5_get(&tab, &[("video_id", vid)], &identity) {
        Ok(signed) => match http
            .request("GET", &signed.url, &signed.headers, None, None)
            .await
        {
            Ok(resp) => {
                let text = String::from_utf8_lossy(&resp.body).to_string();
                let head: String = text.chars().take(400).collect();
                println!(
                    "[tab-b] status={} len={} body={head}",
                    resp.status,
                    resp.body.len()
                );
                std::fs::write("/tmp/fq_door_tab.json", &resp.body).ok();
            }
            Err(error) => println!("[tab-b] transport {error:?}"),
        },
        Err(error) => println!("[tab-b] sign {error}"),
    }
}
