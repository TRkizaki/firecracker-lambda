//! The public HTTP API.
//!
//! No authentication in Phase 1 — bind to localhost, or put something in front.
//! Recorded as a known limitation in docs/10-control-plane.md rather than
//! silently omitted.

use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::body::Bytes;
use axum::extract::{Path, State};
use axum::http::{HeaderMap, HeaderName, HeaderValue, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use fcl_proto::Message;
use serde_json::{json, Value};
use tracing::{info, warn};

use crate::pool::{FunctionSpec, Pool, PoolError};

pub fn router(pool: Arc<Pool>) -> Router {
    Router::new()
        .route("/healthz", get(healthz))
        .route("/metrics", get(metrics))
        .route("/functions", post(register).get(list))
        .route("/functions/{name}", get(describe).delete(remove))
        .route("/invoke/{name}", post(invoke))
        .with_state(pool)
}

async fn healthz() -> impl IntoResponse {
    (StatusCode::OK, Json(json!({ "status": "ok" })))
}

async fn register(State(pool): State<Arc<Pool>>, body: Bytes) -> impl IntoResponse {
    // Bytes rather than Json<T>: the Json extractor rejects anything without
    // `Content-Type: application/json` with a 415, and `curl -d '{...}'` sends
    // form-urlencoded. Every example in the docs is written that way, so
    // requiring the header would mean the documented commands do not work.
    let spec: FunctionSpec = match serde_json::from_slice(&body) {
        Ok(s) => s,
        Err(e) => {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({ "error": format!("invalid function spec: {e}") })),
            )
        }
    };
    let name = spec.name.clone();
    let is_new = pool.register(spec.clone()).await;

    // Refilling happens off the request path: registering should return
    // immediately, not block for however long min_warm boots take.
    let p = pool.clone();
    tokio::spawn(async move { p.refill(&spec).await });

    info!(function = %name, new = is_new, "function registered");
    let code = if is_new { StatusCode::CREATED } else { StatusCode::OK };
    (code, Json(json!({ "name": name })))
}

async fn list(State(pool): State<Arc<Pool>>) -> impl IntoResponse {
    Json(pool.list().await)
}

async fn describe(State(pool): State<Arc<Pool>>, Path(name): Path<String>) -> impl IntoResponse {
    match pool.list().await.into_iter().find(|f| f.spec.name == name) {
        Some(f) => (StatusCode::OK, Json(json!(f))),
        None => (StatusCode::NOT_FOUND, Json(json!({ "error": "no such function" }))),
    }
}

async fn remove(State(pool): State<Arc<Pool>>, Path(name): Path<String>) -> impl IntoResponse {
    match pool.get(&name).await {
        Some(_) => {
            pool.drain_function(&name).await;
            (StatusCode::OK, Json(json!({ "name": name, "status": "removed" })))
        }
        None => (StatusCode::NOT_FOUND, Json(json!({ "error": "no such function" }))),
    }
}

async fn invoke(
    State(pool): State<Arc<Pool>>,
    Path(name): Path<String>,
    body: Bytes,
) -> impl IntoResponse {
    let started = Instant::now();

    // See register(): the payload is parsed from raw bytes so that
    // `curl -d '{"name":"world"}'` works without a Content-Type header.
    let payload: Value = if body.is_empty() {
        Value::Null
    } else {
        match serde_json::from_slice(&body) {
            Ok(v) => v,
            Err(e) => {
                return error_response(
                    StatusCode::BAD_REQUEST,
                    json!({ "error": format!("payload is not valid JSON: {e}") }),
                    None,
                    started,
                )
            }
        }
    };

    let spec = match pool.get(&name).await {
        Some(s) => s,
        None => {
            return error_response(
                StatusCode::NOT_FOUND,
                json!({ "error": format!("no such function: {name}") }),
                None,
                started,
            )
        }
    };

    pool.metrics.invocations.fetch_add(1, Ordering::Relaxed);

    let (mut slot, cold) = match pool.checkout(&spec).await {
        Ok(v) => v,
        Err(PoolError::AtCapacity(_)) => {
            pool.metrics.errors.fetch_add(1, Ordering::Relaxed);
            return error_response(
                StatusCode::TOO_MANY_REQUESTS,
                json!({ "error": "function is at its concurrency limit" }),
                Some(false),
                started,
            );
        }
        Err(e) => {
            pool.metrics.errors.fetch_add(1, Ordering::Relaxed);
            warn!(function = %name, error = %e, "cannot obtain a slot");
            return error_response(
                StatusCode::SERVICE_UNAVAILABLE,
                json!({ "error": e.to_string() }),
                Some(true),
                started,
            );
        }
    };

    if cold {
        pool.metrics.cold_starts.fetch_add(1, Ordering::Relaxed);
    }

    let id = format!("inv-{}-{}", slot.config.index, started.elapsed().as_nanos());
    let (msg, reusable) = slot
        .invoke(&id, payload, Duration::from_millis(spec.timeout_ms))
        .await;

    // Returned or destroyed before responding, always. Doing this after the
    // response is written is how slots leak on the error path.
    pool.checkin(&name, slot, reusable).await;

    // Refill in the background so the next caller still finds a warm slot.
    if spec.min_warm > 0 {
        let p = pool.clone();
        let s = spec.clone();
        tokio::spawn(async move { p.refill(&s).await });
    }

    let mut headers = HeaderMap::new();
    insert(&mut headers, "x-fcl-request-id", &id);
    insert(&mut headers, "x-fcl-cold-start", if cold { "true" } else { "false" });
    insert(
        &mut headers,
        "x-fcl-duration-ms",
        &started.elapsed().as_millis().to_string(),
    );

    match msg {
        Message::Response { status, body, .. } => {
            let code = StatusCode::from_u16(status).unwrap_or(StatusCode::OK);
            (code, headers, Json(body)).into_response()
        }
        Message::Error { error_type, error_message, stack, .. } => {
            pool.metrics.errors.fetch_add(1, Ordering::Relaxed);
            // The handler's own error is the useful part, so it is passed
            // through rather than flattened into "internal error".
            let code = match error_type {
                fcl_proto::ErrorType::Timeout => StatusCode::GATEWAY_TIMEOUT,
                fcl_proto::ErrorType::Handler => StatusCode::INTERNAL_SERVER_ERROR,
                _ => StatusCode::BAD_GATEWAY,
            };
            let mut body = json!({
                "errorType": error_type,
                "errorMessage": error_message,
            });
            if let Some(s) = stack {
                body["stack"] = json!(s);
            }
            (code, headers, Json(body)).into_response()
        }
        other => {
            pool.metrics.errors.fetch_add(1, Ordering::Relaxed);
            (
                StatusCode::BAD_GATEWAY,
                headers,
                Json(json!({ "error": format!("unexpected reply: {other:?}") })),
            )
                .into_response()
        }
    }
}

async fn metrics(State(pool): State<Arc<Pool>>) -> impl IntoResponse {
    let m = &pool.metrics;
    let mut out = String::new();
    let tracked = pool.count_tracked().await;

    out.push_str("# HELP fcl_invocations_total Invocations received.\n");
    out.push_str("# TYPE fcl_invocations_total counter\n");
    out.push_str(&format!("fcl_invocations_total {}\n", m.invocations.load(Ordering::Relaxed)));

    out.push_str("# HELP fcl_cold_starts_total Invocations that had to boot a slot.\n");
    out.push_str("# TYPE fcl_cold_starts_total counter\n");
    out.push_str(&format!("fcl_cold_starts_total {}\n", m.cold_starts.load(Ordering::Relaxed)));

    out.push_str("# HELP fcl_errors_total Invocations that failed.\n");
    out.push_str("# TYPE fcl_errors_total counter\n");
    out.push_str(&format!("fcl_errors_total {}\n", m.errors.load(Ordering::Relaxed)));

    out.push_str("# HELP fcl_slots Slots currently tracked by the supervisor.\n");
    out.push_str("# TYPE fcl_slots gauge\n");
    out.push_str(&format!("fcl_slots {tracked}\n"));

    out.push_str("# HELP fcl_slots_reaped_total Warm slots destroyed for exceeding idle_ttl.\n");
    out.push_str("# TYPE fcl_slots_reaped_total counter\n");
    out.push_str(&format!("fcl_slots_reaped_total {}\n", m.reaped.load(Ordering::Relaxed)));

    // Worth alerting on even though no request ever failed: a rising count means
    // slots are dying quietly between invocations.
    out.push_str("# HELP fcl_slots_unhealthy_total Warm slots destroyed for failing a health check.\n");
    out.push_str("# TYPE fcl_slots_unhealthy_total counter\n");
    out.push_str(&format!("fcl_slots_unhealthy_total {}\n", m.unhealthy.load(Ordering::Relaxed)));

    out.push_str("# HELP fcl_slot_leaks_total Slots the supervisor lost track of. Must be 0.\n");
    out.push_str("# TYPE fcl_slot_leaks_total counter\n");
    out.push_str(&format!("fcl_slot_leaks_total {}\n", m.slot_leaks.load(Ordering::Relaxed)));

    for f in pool.list().await {
        out.push_str(&format!(
            "fcl_function_warm{{function=\"{}\"}} {}\nfcl_function_busy{{function=\"{}\"}} {}\n",
            f.spec.name, f.warm, f.spec.name, f.busy
        ));
    }

    ([(axum::http::header::CONTENT_TYPE, "text/plain; version=0.0.4")], out)
}

fn insert(headers: &mut HeaderMap, name: &'static str, value: &str) {
    if let Ok(v) = HeaderValue::from_str(value) {
        headers.insert(HeaderName::from_static(name), v);
    }
}

fn error_response(
    code: StatusCode,
    body: Value,
    cold: Option<bool>,
    started: Instant,
) -> axum::response::Response {
    let mut headers = HeaderMap::new();
    if let Some(c) = cold {
        insert(&mut headers, "x-fcl-cold-start", if c { "true" } else { "false" });
    }
    insert(
        &mut headers,
        "x-fcl-duration-ms",
        &started.elapsed().as_millis().to_string(),
    );
    (code, headers, Json(body)).into_response()
}
