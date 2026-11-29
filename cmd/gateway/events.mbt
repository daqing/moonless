///|
// Internal event intake: POST /api/events accepts any trigger event,
// matches it against the registry's declared triggers, and dispatches
// every match to the runner (cron scheduler, S3 audit events, ...).

///|
async fn handle_event(
  ctx : @shared.RequestContext,
  cfg : GatewayConfig,
) -> Unit {
  let payload = @shared.read_json_body(ctx)
  // fluent-bit batches several audit records into one JSON array.
  let items : Array[Json] = match payload {
    Array(events) => events
    single => [single]
  }
  let dispatches : Array[Json] = []
  for item in items {
    for entry in dispatch_event(cfg, item) {
      dispatches.push(entry)
    }
  }
  @shared.send_json(ctx.conn, 200, Json::array(dispatches))
}

///|
async fn dispatch_event(cfg : GatewayConfig, payload : Json) -> Array[Json] {
  let event : @shared.Event? = if payload is Object(obj) &&
    obj.get("event_type") is Some(_) {
    @shared.log_info(
      service="gateway",
      message="received SeaweedFS filer event: \{payload.stringify()}",
    )
    adapt_seaweedfs_event(payload)
  } else {
    Some(@shared.Event::from_json(payload))
  }
  guard event is Some(event) else { return [] }
  let target_function = if payload is Object(obj) &&
    obj.get("function") is Some(String(name)) {
    Some(name)
  } else {
    None
  }
  let records = registry_all(cfg)
  let dispatches : Array[Json] = []
  for name, record in records {
    if target_function is Some(target) && target != name {
      continue
    }
    if trigger_matches(record.manifest.triggers, event) {
      @shared.log_info(
        service="gateway",
        message="dispatching event to \{name}",
      )
      let result = dispatch_run(cfg, name, event)
      let entry : Map[String, Json] = Map([])
      entry["name"] = Json::string(name)
      entry["result"] = result.to_json()
      dispatches.push(Json::object(entry))
    }
  }
  dispatches
}

///|
async fn dispatch_run(
  cfg : GatewayConfig,
  name : String,
  event : @shared.Event,
) -> @shared.RunResult {
  let record = registry_all(cfg).get(name)
  let build_id = match record {
    Some(record) => record.build_id
    None => ""
  }
  let limits = match record {
    Some(record) => Some(record.manifest.limits)
    None => None
  }
  let (runner_url, upload_required) = select_runner(cfg)
  let result = run_on_runner(
    cfg,
    name,
    event,
    runner_url,
    upload_required~,
    build_id~,
    limits~,
  )
  // The default runner writes its own run log. A remote node keeps its log
  // under its own data root, which the gateway's logs API cannot read, so the
  // gateway records the result here to keep `moonless logs`/`runs` complete
  // across a multi-node pool.
  if upload_required {
    append_gateway_run_log(cfg, name, event, result)
  }
  result
}

///|
async fn append_gateway_run_log(
  cfg : GatewayConfig,
  name : String,
  event : @shared.Event,
  result : @shared.RunResult,
) -> Unit {
  let record = @shared.RunLogRecord(
    ts=@shared.format_timestamp(@async.now()),
    name~,
    event~,
    exit_code=result.exit_code,
    duration_ms=result.duration_ms,
    truncated=result.truncated,
    stderr=result.stderr,
  )
  let store = @shared.LogStore::new(dir=cfg.data_root + "/logs/" + name)
  store.append(record.to_line()) catch {
    _ =>
      @shared.log_warn(
        service="gateway",
        message="failed to append run log for \{name}",
      )
  }
}

///|
async fn run_on_runner(
  cfg : GatewayConfig,
  name : String,
  event : @shared.Event,
  runner_url : String,
  upload_required~ : Bool,
  build_id~ : String,
  limits~ : @shared.FunctionLimits?,
) -> @shared.RunResult {
  if upload_required && build_id != "" {
    match ensure_runner_module(cfg, runner_url, name, build_id) {
      None =>
        @shared.log_info(
          service="gateway",
          message="uploaded \{name} build=\{build_id} to runner \{runner_url}",
        )
      Some(reason) => {
        @shared.log_error(
          service="gateway",
          message="module upload to \{runner_url} failed: \{reason}",
        )
        return @shared.RunResult(
          stdout="",
          stderr="moonless: failed to upload module to runner: \{reason}",
          exit_code=127,
        )
      }
    }
  }
  let response = @shared.http_post_json(
    runner_url + "/run",
    @shared.RunRequest(name~, event~, build_id~, limits?).to_json(),
    timeout_ms=70_000,
  ) catch {
    _ =>
      return @shared.RunResult(
        stdout="",
        stderr="moonless: runner unreachable",
        exit_code=127,
      )
  }
  @shared.RunResult::from_json(response) catch {
    _ =>
      @shared.RunResult(
        stdout="",
        stderr="moonless: runner protocol error",
        exit_code=127,
      )
  }
}

///|
fn trigger_matches(
  triggers : @shared.ManifestTriggers,
  event : @shared.Event,
) -> Bool {
  match event {
    Http(_) => triggers.http_enabled
    Cron(_) => triggers.cron is Some(_)
    S3(e) =>
      match triggers.s3 {
        Some(s3) => s3.bucket == e.bucket && has_event(s3.methods, e.event_name)
        None => false
      }
  }
}

///|
fn has_event(events : Array[String], name : String) -> Bool {
  for event in events {
    if event == name {
      return true
    }
  }
  false
}
