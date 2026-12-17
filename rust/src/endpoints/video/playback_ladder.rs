//! Offline checks for the playback ladder pieces that do not need the
//! network: the anonymous door body shape and the video_tab GET signature.

use super::*;

fn gunzip_json(body: &[u8]) -> Value {
    let plain = crate::crypto::gunzip(body).expect("playback body must gunzip");
    serde_json::from_slice(&plain).expect("playback body must be JSON")
}

#[test]
fn anonymous_body_adds_video_id_and_content_type_to_the_v5_body() {
    let anon = gunzip_json(&anonymous_playback_body("vid-9").expect("anon body"));
    assert_eq!(anon["video_id"], "vid-9");
    assert_eq!(anon["content_type"], 1);
    assert_eq!(anon["mixed_video_id_map"]["1004"][0], "vid-9");
    assert_eq!(anon["dr_scene"], "player");

    let plain = gunzip_json(&v5_playback_body("vid-9").expect("v5 body"));
    assert!(plain.get("video_id").is_none());
    assert!(plain.get("content_type").is_none());
    assert_eq!(plain["mixed_video_id_map"]["1004"][0], "vid-9");
}

#[test]
fn video_tab_get_signs_with_the_full_envelope_and_no_body_headers() {
    let identity = crate::sign::v5::V5Identity {
        device_id: "dev-1",
        install_id: "iid-2",
        cdid: "cdid-3",
    };
    let signed =
        crate::sign::v5::sign_playback_v5_get(VIDEO_TAB_BASE, &[("video_id", "vid-9")], &identity)
            .expect("GET playback signature");
    let query = signed.url.split_once('?').expect("GET query").1;
    assert!(query.contains("video_id=vid-9"));
    assert!(crate::sign::v5::playback_envelope_is_full(query));
    assert!(signed.headers.iter().all(|(name, _)| !matches!(
        name.as_str(),
        "Content-Type" | "Content-Encoding" | "x-ss-stub"
    )));
}

#[test]
fn ladder_routes_put_the_anonymous_door_first() {
    let tags: Vec<&str> = crate::upstream::playback_routes::routes()
        .iter()
        .map(|route| route.tag())
        .collect();
    assert_eq!(tags, vec!["anon", "v5", "model-a", "model-c", "tab-b"]);
}

#[test]
fn door_body_without_video_payload_is_a_failure_not_a_success() {
    // D5: a success envelope with no payload used to stop the ladder
    // and clear the door's parking as if it had served the episode.
    for raw in [
        br#"{"code":0,"data":{}}"#.as_slice(),
        br#"{"code":0,"data":null}"#.as_slice(),
        br#"{"success":true}"#.as_slice(),
        b"<html>challenge</html>".as_slice(),
    ] {
        assert_eq!(
            classify_playback_door_body(raw.to_vec(), "vid-9", "anon"),
            PlaybackDoorOutcome::Failed,
            "payload-less body must not count as success: {}",
            String::from_utf8_lossy(raw)
        );
    }
    assert_eq!(
        classify_playback_door_body(Vec::new(), "vid-9", "anon"),
        PlaybackDoorOutcome::Empty
    );
    assert_eq!(
        classify_playback_door_body(
            br#"{"code":10001,"message":"rejected"}"#.to_vec(),
            "vid-9",
            "anon"
        ),
        PlaybackDoorOutcome::Failed
    );
    let with_payload =
        br#"{"code":0,"data":{"1004":{"vid-9":{"video_list":{"video_1":{"main_url":"https://cdn.example/v.mp4"}}}}}}"#
            .to_vec();
    assert_eq!(
        classify_playback_door_body(with_payload.clone(), "vid-9", "anon"),
        PlaybackDoorOutcome::Body(with_payload)
    );
}

#[test]
fn door_body_with_decided_codec_rejection_is_a_payload_not_a_failure() {
    // The phoenix shape carries no video_model, and a bytevc2-only
    // tier list has no compatible URL: D5 judged it payload-less, so
    // every door "failed" and the terminal codec rejection surfaced
    // as the generic chain-failure message instead of
    // 该视频暂不支持播放.
    let rejected = br#"{"data":{"video_info_list_map":{"vid-9":[
        {"play_info_list":[{"main_url":"https://cdn.example/v.mp4","codec_type":"bytevc2"}]}
    ]}}}"#
        .to_vec();
    assert_eq!(
        classify_playback_door_body(rejected.clone(), "vid-9", "v5"),
        PlaybackDoorOutcome::Body(rejected)
    );
    // The same shape with no tiers at all is still payload-less and
    // must keep walking the ladder.
    let empty = br#"{"data":{"video_info_list_map":{"vid-9":[
        {"play_info_list":[]}
    ]}}}"#
        .to_vec();
    assert_eq!(
        classify_playback_door_body(empty, "vid-9", "v5"),
        PlaybackDoorOutcome::Failed
    );
}
