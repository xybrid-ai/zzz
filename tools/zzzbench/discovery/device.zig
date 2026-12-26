//! Transport-neutral device records used by discovery, selection, and
//! bootstrap. Strings are owned by the caller's process-lifetime arena.

const std = @import("std");

pub const Platform = enum {
    android,
    ios,
    host,
    /// A Linux device reached over `ssh:HOST:DIR` (a Raspberry Pi).
    linux,

    /// What a listing calls it. Static.
    pub fn label(self: Platform) []const u8 {
        return switch (self) {
            .android => "android",
            .ios => "ios",
            .host => "macos",
            .linux => "linux",
        };
    }
};

/// Where discovery heard of a device.
pub const Source = enum {
    /// A transport found it, or config.toml's `ssh_hosts` names it.
    discovered,
    /// An alias from ~/.ssh/config: listed in its own group, collapsed at
    /// first, and asked what it is only once that group is opened.
    ssh_config,
};

/// How ssh reaches a host, as `ssh -G` says.
pub const Route = enum {
    direct,
    /// Through a ProxyJump: another ssh, which the askpass route covers.
    jump,
    /// Through a ProxyCommand, which may be anything — a cloud login that
    /// opens a browser — so such a host is not asked anything before it is
    /// launched.
    command,
};

pub const ProbeState = enum {
    live,
    missing,
    unknown,

    /// What a listing calls it. Static.
    pub fn label(self: ProbeState) []const u8 {
        return @tagName(self);
    }
};

/// One device a picker or a listing shows. Every copy borrows the same strings.
pub const Candidate = struct {
    platform: Platform,
    /// Stable transport identifier: adb serial, CoreDevice identifier,
    /// or `localhost` for the host.
    id: []const u8,
    name: []const u8,
    soc: []const u8 = "",
    transport: []const u8,
    /// Transport-level readiness (`device`, `unauthorized`, `offline`,
    /// `paired`, or `ready`). Kept separate from probe state so discovery can
    /// explain why an attached device cannot be launched.
    transport_state: []const u8 = "ready",
    selectable: bool = true,
    /// Filled when discovery can address the probe directly. Android
    /// receives an endpoint only after `adb forward` during prepare.
    endpoint: []const u8 = "",
    probe_state: ProbeState = .unknown,
    source: Source = .discovered,
    /// `user@host:port`, as `ssh -G` resolves an SSH config alias.
    address: []const u8 = "",
    route: Route = .direct,
    /// Shown in place of `platform.label()` once an SSH host has said what
    /// it runs ("macos" for a Mac reached over ssh).
    platform_label: []const u8 = "",
    /// What the picker says about the row under its cursor: a model name, an
    /// address, why the host cannot be used.
    detail: []const u8 = "",

    /// Not asked anything yet, waiting to be, or being asked now.
    pub fn unchecked(self: Candidate) bool {
        return std.mem.eql(u8, self.transport_state, state_unchecked) or
            std.mem.eql(u8, self.transport_state, state_queued) or
            std.mem.eql(u8, self.transport_state, state_checking);
    }

    /// The PLATFORM cell, empty while nothing is known. Borrows the row's own text.
    pub fn platformName(self: Candidate) []const u8 {
        if (self.unchecked()) return "";
        return if (self.platform_label.len > 0) self.platform_label else self.platform.label();
    }
};

/// An SSH config host nobody has asked anything yet.
pub const state_unchecked = "unchecked";
/// An SSH config host that will be asked once those before it have answered.
pub const state_queued = "queued";
/// An SSH config host being asked what it is.
pub const state_checking = "checking…";
