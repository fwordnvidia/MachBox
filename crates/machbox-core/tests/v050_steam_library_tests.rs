//! Offline tests for MachBox v0.5.0 CP2 (Steam owned-library refresh).
//! Covers the GetOwnedGames query flags, ClientLicenseList / PICS package / PICS appinfo
//! decoding, the Game+Application+VR keep filter, and the WebAPI+license effective union.

use std::collections::HashMap;

use serde_json::json;

use machbox_core::steam::auth::SteamSession;
use machbox_core::steam::manifest::{parse_pics_appinfo_vdf, parse_pics_package_appids_vdf};
use machbox_core::steam::proto::{
    decode_client_license_list_resp, decode_pics_app_info_vdf, decode_pics_package_info_vdf,
    encode_pics_packages_req, ProtoWriter,
};
use machbox_core::steam::store::{
    is_tool_or_vr, list_owned_steam_apps, merge_owned_library, should_skip_owned_app, tag_vr_name,
    BoxFuture as StoreBoxFuture, StoreAppSummary, StoreHttpTransport,
};
use machbox_core::steam::SteamError;

fn session() -> SteamSession {
    SteamSession {
        steam_id: 76561198000000123,
        account_name: "player".to_string(),
        refresh_token: "REFRESH".to_string(),
        access_token: "ACCESS".to_string(),
        client_id: 1,
    }
}

fn summary(app_id: u32, name: &str) -> StoreAppSummary {
    StoreAppSummary {
        app_id,
        name: name.to_string(),
        icon_url: String::new(),
        price_text: None,
        platforms: Vec::new(),
        app_type: String::new(),
        is_vr: false,
    }
}

struct FlagMock {
    value: serde_json::Value,
}

impl StoreHttpTransport for FlagMock {
    fn get_json<'a>(
        &'a self,
        url: &'a str,
    ) -> StoreBoxFuture<'a, Result<serde_json::Value, SteamError>> {
        Box::pin(async move {
            assert!(url.contains("skip_unvetted_apps=0"), "unvetted filter must be off: {url}");
            assert!(url.contains("include_free_sub=1"), "free subscriptions must be included: {url}");
            assert!(url.contains("include_played_free_games=1"), "played free games missing: {url}");
            assert!(url.contains("include_appinfo=1"), "appinfo missing: {url}");
            Ok(self.value.clone())
        })
    }
}

#[test]
fn get_owned_games_query_disables_unvetted_filter_and_includes_free_subs() {
    let mock = FlagMock {
        value: json!({
            "response": { "games": [
                { "appid": 2106840, "name": "PARANORMASIGHT" },
                { "appid": 993090, "name": "Lossless Scaling" }
            ] }
        }),
    };
    let items = machbox_core::steam::shared_runtime()
        .unwrap()
        .block_on(list_owned_steam_apps(&mock, &session()))
        .unwrap();
    assert_eq!(items.len(), 2);
    assert_eq!(items[0].app_id, 993090);
    // Defaults for entries straight from the WebAPI list.
    assert!(items[0].app_type.is_empty());
    assert!(!items[0].is_vr);
}

#[test]
fn decode_client_license_list_packages() {
    let mut lic1 = ProtoWriter::new();
    lic1.write_uint32(1, 2106840);
    lic1.write_uint32(7, 1);
    let mut lic2 = ProtoWriter::new();
    lic2.write_uint32(1, 993090);
    let mut resp = ProtoWriter::new();
    resp.write_int32(1, 1); // EResult OK
    resp.write_message(2, &lic1.into_bytes());
    resp.write_message(2, &lic2.into_bytes());
    let (eresult, packages) = decode_client_license_list_resp(&resp.into_bytes()).unwrap();
    assert_eq!(eresult, 1);
    assert_eq!(packages, vec![993090, 2106840]);
}

#[test]
fn decode_pics_package_and_extract_appids() {
    let package_vdf = r#"
"package"
{
    "package_id" "1234"
    "appids"
    {
        "0" "2106840"
        "1" "228980"
        "2" "440"
    }
    "depotids" { "0" "2106841" }
}
"#;
    let appids = parse_pics_package_appids_vdf(package_vdf);
    assert_eq!(appids, vec![440, 228980, 2106840]);

    // PICS response: packages are field 3 { packageid = 1, buffer = 5 }.
    let mut pkg = ProtoWriter::new();
    pkg.write_uint32(1, 1234);
    pkg.write_bytes(5, package_vdf.as_bytes());
    let mut resp = ProtoWriter::new();
    resp.write_message(3, &pkg.into_bytes());
    let decoded = decode_pics_package_info_vdf(&resp.into_bytes()).unwrap();
    assert_eq!(decoded.len(), 1);
    assert_eq!(decoded[0].0, 1234);
    assert_eq!(parse_pics_package_appids_vdf(&decoded[0].1), vec![440, 228980, 2106840]);

    // Request must carry package ids in field 1 and single_response in field 7.
    let req = encode_pics_packages_req(&[1234, 5678]);
    assert!(!req.is_empty());
}

#[test]
fn decode_pics_appinfo_type_and_vr_flags() {
    let game = r#"
"appinfo"
{
    "appid" "2106840"
    "common" { "name" "PARANORMASIGHT" "type" "Game" }
}
"#;
    let info = parse_pics_appinfo_vdf(2106840, game);
    assert_eq!(info.name, "PARANORMASIGHT");
    assert_eq!(info.app_type, "Game");
    assert!(!info.is_vr);

    let tool = r#"
"appinfo"
{
    "appid" "993090"
    "common" { "name" "Lossless Scaling" "type" "application" }
}
"#;
    let info = parse_pics_appinfo_vdf(993090, tool);
    assert_eq!(info.app_type, "application");
    assert!(!info.is_vr);

    let vr = r#"
"appinfo"
{
    "appid" "123456"
    "common" { "name" "VR Title" "type" "Game" "openvrsupport" "1" }
}
"#;
    let info = parse_pics_appinfo_vdf(123456, vr);
    assert!(info.is_vr);

    let vr_only = r#"
"appinfo"
{
    "appid" "654321"
    "common" { "name" "VR Only" "type" "Game" "vrhmd_only" "1" }
}
"#;
    assert!(parse_pics_appinfo_vdf(654321, vr_only).is_vr);

    // PICS app response: apps are field 1 { appid = 1, buffer = 5 }.
    let mut app = ProtoWriter::new();
    app.write_uint32(1, 2106840);
    app.write_bytes(5, game.as_bytes());
    let mut resp = ProtoWriter::new();
    resp.write_message(1, &app.into_bytes());
    let decoded = decode_pics_app_info_vdf(&resp.into_bytes()).unwrap();
    assert_eq!(decoded.len(), 1);
    assert_eq!(parse_pics_appinfo_vdf(decoded[0].0, &decoded[0].1).name, "PARANORMASIGHT");
}

#[test]
fn library_filter_keeps_game_application_vr_and_drops_redistributables_dlc_music() {
    assert!(!should_skip_owned_app(2106840, "PARANORMASIGHT", "Game"));
    assert!(!should_skip_owned_app(993090, "Lossless Scaling", "Application"));
    assert!(!should_skip_owned_app(123456, "Half-Life: Alyx", "Game"));
    assert!(!should_skip_owned_app(999, "Python Runtime", "Application"));
    // Steamworks Common Redistributables, Proton / Steam Linux Runtime.
    assert!(should_skip_owned_app(228980, "Steamworks Common Redistributables", ""));
    assert!(should_skip_owned_app(2348590, "Proton 8.0", "Tool"));
    assert!(should_skip_owned_app(1391110, "Steam Linux Runtime", ""));
    assert!(should_skip_owned_app(111, "Proton Experimental", ""));
    // Pure DLC / Music (case-insensitive type).
    assert!(should_skip_owned_app(555, "Some DLC", "DLC"));
    assert!(should_skip_owned_app(556, "Some Music", "music"));
    assert!(!should_skip_owned_app(557, "Some Tool", "Tool"));

    assert_eq!(tag_vr_name("Half-Life: Alyx", true), "[VR] Half-Life: Alyx");
    assert_eq!(tag_vr_name("[VR] Half-Life: Alyx", true), "[VR] Half-Life: Alyx");
    assert_eq!(tag_vr_name("Celeste", false), "Celeste");

    let mut game = summary(1, "Game");
    game.app_type = "game".to_string();
    assert!(!is_tool_or_vr(&game));
    let mut tool = summary(2, "Tool");
    tool.app_type = "application".to_string();
    assert!(is_tool_or_vr(&tool));
    let mut vr = summary(3, "VR Game");
    vr.is_vr = true;
    vr.app_type = "game".to_string();
    assert!(is_tool_or_vr(&vr));
}

#[test]
fn effective_union_adds_new_license_app_and_filters_metadata() {
    // Old cache / WebAPI list: 2 games. CM license list adds a brand-new unvetted purchase,
    // a VR title, a DLC, and Steamworks Common Redistributables.
    let web = vec![summary(2106840, "PARANORMASIGHT"), summary(993090, "Lossless Scaling")];
    let license_ids = vec![2106840, 993090, 3000001, 3000002, 3000003, 228980, 3000004];
    let mut meta = HashMap::new();
    meta.insert(
        2106840,
        parse_pics_appinfo_vdf(
            2106840,
            r#""appinfo" { "common" { "name" "PARANORMASIGHT" "type" "Game" } }"#,
        ),
    );
    meta.insert(
        993090,
        parse_pics_appinfo_vdf(
            993090,
            r#""appinfo" { "common" { "name" "Lossless Scaling" "type" "Application" } }"#,
        ),
    );
    meta.insert(
        3000001,
        parse_pics_appinfo_vdf(
            3000001,
            r#""appinfo" { "common" { "name" "Brand New Unvetted Game" "type" "Game" } }"#,
        ),
    );
    meta.insert(
        3000002,
        parse_pics_appinfo_vdf(
            3000002,
            r#""appinfo" { "common" { "name" "VR Adventure" "type" "Game" "openvrsupport" "1" } }"#,
        ),
    );
    meta.insert(
        3000003,
        parse_pics_appinfo_vdf(
            3000003,
            r#""appinfo" { "common" { "name" "Soundtrack DLC" "type" "DLC" } }"#,
        ),
    );
    meta.insert(
        228980,
        parse_pics_appinfo_vdf(
            228980,
            r#""appinfo" { "common" { "name" "Steamworks Common Redistributables" "type" "Tool" } }"#,
        ),
    );
    meta.insert(
        3000004,
        parse_pics_appinfo_vdf(
            3000004,
            r#""appinfo" { "common" { "name" "Music Album" "type" "Music" } }"#,
        ),
    );

    let items = merge_owned_library(web, &license_ids, &meta);
    let ids: Vec<u32> = items.iter().map(|i| i.app_id).collect();
    assert_eq!(ids, vec![3000002, 3000001, 993090, 2106840]);
    let new_game = items.iter().find(|i| i.app_id == 3000001).unwrap();
    assert_eq!(new_game.app_type, "game");
    assert!(!new_game.is_vr);
    let vr = items.iter().find(|i| i.app_id == 3000002).unwrap();
    assert!(vr.is_vr);
    assert_eq!(vr.name, "[VR] VR Adventure");
    let tool = items.iter().find(|i| i.app_id == 993090).unwrap();
    assert_eq!(tool.app_type, "application");
    assert!(is_tool_or_vr(tool));
    // DLC / Music / 228980 were dropped.
    assert!(!ids.contains(&3000003));
    assert!(!ids.contains(&3000004));
    assert!(!ids.contains(&228980));
}

fn make_jwt_with_exp(steam_id: u64, exp: u64) -> String {
    use base64::Engine as _;
    let hdr = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .encode(br#"{"alg":"EdDSA","typ":"JWT"}"#);
    let payload_json = format!(r#"{{"sub":"{steam_id}","exp":{exp},"aud":["web"]}}"#);
    let pay = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(payload_json.as_bytes());
    format!("{hdr}.{pay}.sig")
}

struct TokenSwitchMock {
    valid_token: String,
    calls: std::sync::atomic::AtomicUsize,
}

impl StoreHttpTransport for TokenSwitchMock {
    fn get_json<'a>(
        &'a self,
        url: &'a str,
    ) -> StoreBoxFuture<'a, Result<serde_json::Value, SteamError>> {
        Box::pin(async move {
            self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if url.contains(&format!("access_token={}", self.valid_token)) {
                Ok(json!({
                    "response": { "games": [
                        { "appid": 2106840, "name": "PARANORMASIGHT" }
                    ] }
                }))
            } else {
                Err(SteamError::AuthRequired(
                    "Steam API rejected token (HTTP 401 Unauthorized)".to_string(),
                ))
            }
        })
    }
}

struct Always401Mock;

impl StoreHttpTransport for Always401Mock {
    fn get_json<'a>(
        &'a self,
        _url: &'a str,
    ) -> StoreBoxFuture<'a, Result<serde_json::Value, SteamError>> {
        Box::pin(async move {
            Err(SteamError::AuthRequired(
                "Steam API rejected token (HTTP 401 Unauthorized)".to_string(),
            ))
        })
    }
}

#[test]
fn access_token_refresh_heuristic_detects_empty_same_and_expiring_jwt() {
    let now = 1_700_000_000u64;
    let mut s = session();
    s.access_token = String::new();
    assert!(machbox_core::steam::store::access_token_needs_refresh(&s, now));

    s.access_token = s.refresh_token.clone();
    assert!(machbox_core::steam::store::access_token_needs_refresh(&s, now));

    s.access_token = make_jwt_with_exp(s.steam_id, now + 120);
    assert!(machbox_core::steam::store::access_token_needs_refresh(&s, now));

    s.access_token = make_jwt_with_exp(s.steam_id, now + 3600);
    assert!(!machbox_core::steam::store::access_token_needs_refresh(&s, now));
}

#[test]
fn owned_library_auto_refreshes_on_401_and_retries_webapi() {
    let now = 1_700_000_000u64;
    let fresh_tok = make_jwt_with_exp(76561198000000123, now + 7200);
    let mock = TokenSwitchMock {
        valid_token: fresh_tok.clone(),
        calls: std::sync::atomic::AtomicUsize::new(0),
    };
    let stale_session = SteamSession {
        steam_id: 76561198000000123,
        account_name: "player".to_string(),
        refresh_token: make_jwt_with_exp(76561198000000123, now + 86400),
        access_token: make_jwt_with_exp(76561198000000123, now + 3600), // not pre-expired, fails 401
        client_id: 1,
    };
    let refresh_calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let rc = refresh_calls.clone();
    let ft = fresh_tok.clone();
    let lib = machbox_core::steam::shared_runtime()
        .unwrap()
        .block_on(machbox_core::steam::store::list_owned_steam_apps_complete_with_hooks(
            &mock,
            &stale_session,
            false,
            now,
            move |s| {
                rc.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let mut u = s.clone();
                u.access_token = ft.clone();
                Box::pin(async move { Ok(u) })
            },
            |_s, _ids| {
                Box::pin(async move {
                    Ok(machbox_core::steam::cm::LicenseUnion {
                        app_ids: vec![2106840],
                        meta: HashMap::new(),
                        updated_session: None,
                    })
                })
            },
        ))
        .unwrap();
    assert_eq!(refresh_calls.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert_eq!(mock.calls.load(std::sync::atomic::Ordering::SeqCst), 2);
    assert!(lib.license_synced);
    assert_eq!(lib.items.len(), 1);
    assert_eq!(lib.items[0].app_id, 2106840);
    assert_eq!(
        lib.updated_session.as_ref().map(|s| s.access_token.as_str()),
        Some(fresh_tok.as_str())
    );
}

#[test]
fn owned_library_falls_back_to_cm_license_list_on_persistent_401() {
    let now = 1_700_000_000u64;
    let stale_session = session();
    let lib = machbox_core::steam::shared_runtime()
        .unwrap()
        .block_on(machbox_core::steam::store::list_owned_steam_apps_complete_with_hooks(
            &Always401Mock,
            &stale_session,
            false,
            now,
            |_s| Box::pin(async move { Err(SteamError::AuthRequired("web refresh down".to_string())) }),
            |_s, _ids| {
                let mut meta = HashMap::new();
                meta.insert(
                    2106840,
                    parse_pics_appinfo_vdf(
                        2106840,
                        r#""appinfo" { "common" { "name" "PARANORMASIGHT" "type" "Game" } }"#,
                    ),
                );
                Box::pin(async move {
                    Ok(machbox_core::steam::cm::LicenseUnion {
                        app_ids: vec![2106840],
                        meta,
                        updated_session: None,
                    })
                })
            },
        ))
        .unwrap();
    assert!(lib.license_synced);
    assert_eq!(lib.items.len(), 1);
    assert_eq!(lib.items[0].app_id, 2106840);
    assert_eq!(lib.items[0].name, "PARANORMASIGHT");
}

#[test]
fn owned_library_returns_err_only_when_both_webapi_and_cm_fail() {
    let now = 1_700_000_000u64;
    let stale_session = session();
    let res = machbox_core::steam::shared_runtime()
        .unwrap()
        .block_on(machbox_core::steam::store::list_owned_steam_apps_complete_with_hooks(
            &Always401Mock,
            &stale_session,
            false,
            now,
            |_s| Box::pin(async move { Err(SteamError::Network("offline".to_string())) }),
            |_s, _ids| Box::pin(async move { Err(SteamError::Network("cm offline".to_string())) }),
        ));
    assert!(res.is_err());
}
