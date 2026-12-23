use zgx_script::ScriptHost;

pub(crate) fn install(host: &ScriptHost) {
    host.async_action("sharing.project", |args| async move {
        crate::plugins::preview::refuse("sharing.project")?;
        let result = crate::engine::get()
            .call("ProjectSharing", crate::plugins::value_json(&args))
            .await
            .map_err(|error| error.to_string())?;
        Ok(crate::plugins::json_value(&result))
    });
    host.async_action("sharing.coordination", |args| async move {
        crate::plugins::preview::refuse("sharing.coordination")?;
        let result = crate::engine::get()
            .call("ProjectCoordination", crate::plugins::value_json(&args))
            .await
            .map_err(|error| error.to_string())?;
        Ok(crate::plugins::json_value(&result))
    });
}
