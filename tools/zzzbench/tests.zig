//! Test aggregator for zzzbench.
//!
//! `zig build test` roots one test artifact here so every unit
//! is reachable from a single run. Tests live next to the code they
//! cover, not in this file.

test {
    _ = @import("ssh_check_test.zig");
    _ = @import("bundle.zig");
    _ = @import("comparison/aggregate.zig");
    _ = @import("comparison/json.zig");
    _ = @import("comparison/live.zig");
    _ = @import("comparison/markdown.zig");
    _ = @import("comparison/plan.zig");
    _ = @import("comparison/prepare.zig");
    _ = @import("comparison/receipt.zig");
    _ = @import("comparison/result.zig");
    _ = @import("comparison/run.zig");
    _ = @import("comparison/table.zig");
    _ = @import("config_file.zig");
    _ = @import("main.zig");
    _ = @import("open_devices.zig");
    _ = @import("device_comparison.zig");
    _ = @import("cli.zig");
    _ = @import("engine.zig");
    _ = @import("engine_command.zig");
    _ = @import("engine_manifest.zig");
    _ = @import("engine_registry.zig");
    _ = @import("output.zig");
    _ = @import("compare_command.zig");
    _ = @import("engine_parser.zig");
    _ = @import("exec_client.zig");
    _ = @import("failing_allocator.zig");
    _ = @import("logos_preview.zig");
    _ = @import("peer.zig");
    _ = @import("process.zig");
    _ = @import("remote_digest.zig");
    _ = @import("series.zig");
    _ = @import("ssh_store.zig");
    _ = @import("ssh_transport.zig");
    _ = @import("ssh_askpass.zig");
    _ = @import("ssh_login.zig");
    _ = @import("discovery/ssh_config.zig");
    _ = @import("discovery/ssh_checks.zig");
    _ = @import("discovery/workers.zig");
    _ = @import("ssh_client.zig");
    _ = @import("ssh_check.zig");
    _ = @import("ssh_check_report.zig");
    _ = @import("ssh_check_fixtures.zig");
    _ = @import("wire.zig");
    _ = @import("discovery/android.zig");
    _ = @import("discovery/bootstrap_android.zig");
    _ = @import("discovery/bootstrap_ssh.zig");
    _ = @import("discovery/catalog.zig");
    _ = @import("discovery/device.zig");
    _ = @import("discovery/host_probe.zig");
    _ = @import("discovery/ios.zig");
    _ = @import("discovery/setup.zig");
    _ = @import("discovery/ssh.zig");
    _ = @import("device_picker.zig");
    _ = @import("keys.zig");
    _ = @import("model_catalog.zig");
    _ = @import("model_picker.zig");
    _ = @import("model_selection.zig");
    _ = @import("model_sync.zig");
    _ = @import("params_editor.zig");
    _ = @import("run_policy.zig");
    _ = @import("tty.zig");
    _ = @import("ui/comparison_screen.zig");
    _ = @import("ui/credit.zig");
    _ = @import("ui/picker_screen.zig");
    _ = @import("ui/dashboard.zig");
    _ = @import("ui/hero.zig");
    _ = @import("ui/logos.zig");
    _ = @import("ui/output.zig");
    _ = @import("ui/peer_band.zig");
    _ = @import("ui/race.zig");
    _ = @import("ui/splash.zig");
    _ = @import("ui/state.zig");
    _ = @import("ui/export.zig");
    _ = @import("ui/stats.zig");
    _ = @import("ui/theme.zig");
    _ = @import("ui/title_bar.zig");
}
