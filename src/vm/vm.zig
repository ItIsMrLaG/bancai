const std = @import("std");

const AST = @import("ast");
const BuildConfig = @import("config");
const Compilation = @import("compilation");
const Profiler = @import("profiler");
const Instruction = Compilation.Instruction;
const Diagnostic = Compilation.Diagnostic;
const Printing = Profiler.Printing;
const Runtime = @import("shared_runtime");
const Memory = Runtime.Memory;
const Types = Runtime.Types;
const Agent = Types.Agent;
const Value = Types.Value;
const Name = Types.Name;
const Special = Types.Special;
const EquationUnnormalized = Types.EquationUnnormalized;

pub const Core = @import("core.zig");
const CoreMode = @import("core_types.zig").CoreMode;
const CoreId = @import("core_types.zig").CoreId;
const CoreRc = @import("core_types.zig").CoreRc;
const CoreRole = @import("core_types.zig").CoreRole;
const VmError = @import("core_types.zig").Error;

pub const Config = @import("config.zig").Config;

pub const MainCtrl = @import("mt/main_ctrl.zig");
pub const WorkerCtrl = @import("mt/worker_ctrl.zig");
pub const WorkerState = @import("mt/worker_ctrl.zig").State;

pub const GlobalCtx = @import("global_ctx.zig").GlobalCtx;
const Multi = @import("mt/multi.zig").Multi;
const Slot = @import("mt/slot.zig").Slot;

pub const Builtin = @import("builtin.zig");
pub const Importer = @import("importer.zig");
pub const Interaction = @import("interactions.zig");
const Link = @import("link.zig");

const VM = @This();
const Self = VM;

const log = std.log.scoped(.vm);

cfg: Config,
profiler: *Profiler,

global_ctx: GlobalCtx,
runtime: *Runtime,

main_core: Core,
vmode: VMode,

const VMode = union(enum) {
    const Single = void;

    s: Single,
    m: Multi,

    fn initS() VMode {
        return .{ .s = {} };
    }

    fn initM(
        cfg: Config,
        runtime: *Runtime,
        gpa: std.mem.Allocator,
        global_ctx: GlobalCtx,
    ) !VMode {
        return .{ .m = try Multi.init(
            cfg.cores_num,
            gpa,
            runtime,
            global_ctx,
            runtime.io,
        ) };
    }

    fn deinit(
        self: *VMode,
        gpa: std.mem.Allocator,
        global_ctx: GlobalCtx,
    ) void {
        switch (self.*) {
            .s => {},
            .m => |*m| {
                m.deinit(global_ctx, gpa);
            },
        }
    }
};

pub fn deinit(self: *Self) void {
    switch (self.vmode) {
        .s => {},
        .m => |*m| {
            std.debug.assert(!m.anyCoreThreadSpawned());

            m.deinit(self.global_ctx, self.runtime.gpa);
        },
    }

    self.global_ctx.deinit(self.runtime.gpa);
}

pub fn init(runtime: *Runtime, cfg: Config, profiler: *Profiler) !Self {
    try cfg.isValid();

    const mode = cfg.getMode();

    var main_core: Core = undefined;
    var vmode: VMode = undefined;

    var global_ctx = try GlobalCtx.init(runtime, cfg);
    errdefer global_ctx.deinit(runtime.gpa);

    switch (mode) {
        .singleThread => {
            vmode = VMode.initS();
            main_core = Core.init(
                CoreId{ .main = {} },
                mode,
                runtime,
                null,
                try global_ctx.createVmLocal(),
                profiler,
            );
        },
        .multiThread => {
            if (Profiler.any_analysis) {
                log.err("profiling is not supported in multithread mode", .{});
                return VmError.NotSupported;
            }

            vmode = try VMode.initM(cfg, runtime, runtime.gpa, global_ctx);
            errdefer vmode.deinit(runtime.gpa, global_ctx);

            main_core = Core.init(
                CoreId{ .main = {} },
                mode,
                runtime,
                Core.CoreCtrl{ .main = vmode.m.main_ctrl },
                try global_ctx.createVmLocal(),
                null,
            );
        },
    }

    return .{
        .main_core = main_core,
        .vmode = vmode,
        .global_ctx = global_ctx,
        .runtime = runtime,
        .cfg = cfg,
        .profiler = profiler,
    };
}

fn objToValueNumber(agent_heap: Memory.Heap(Agent), num: AST.Object) !Value {
    const numtype = try Special.parse(num.name);
    const agent_id = Builtin.BuiltinNameMap.get(Builtin.number_builtin_ident).?;
    const agent = try agent_heap.allocOne();

    agent.* = .{ .id = agent_id };
    agent.ports[0] = Value{ .special = numtype };

    return .{ .agent = agent };
}

fn objToValueAgent(self: *Self, obj: AST.Object) anyerror!Value {
    const portlist = obj.portlist.?;
    const agent_id = try self.runtime.agent_id_map.get(obj.name);
    const arity = try self.runtime.agent_arities.get(agent_id, portlist.len);
    const agent = try self.global_ctx.agent_heap.allocOne();

    agent.* = .{ .id = agent_id };
    {
        var idx: u8 = 0;
        while (idx < arity) : (idx += 1) {
            // Temporary names are needed
            agent.ports[idx] = try self.objToValue(portlist[idx].val);
        }
    }

    return Value{ .agent = agent };
}

fn objToValueName(self: *Self, obj: AST.Object) !Value {
    const name = try self.global_ctx.name_heap.allocOne();

    name.* = .empty;
    try self.runtime.associated_names.put(obj.name, name);

    return .{ .name = name };
}

fn objToValue(
    self: *Self,
    obj: AST.Object,
) anyerror!Value {
    if (obj.isNumber()) {
        const num = obj.portlist.?[0].val;
        return objToValueNumber(self.global_ctx.agent_heap, num);
    }

    if (obj.portlist != null) {
        return self.objToValueAgent(obj);
    }

    if (self.runtime.associated_names.getPtr(obj.name)) |maybe_name| {
        if (maybe_name.*) |name| {
            maybe_name.* = null;
            return (Value{ .name = name }).resolve(self.global_ctx.name_heap);
        } else {
            // Implicitly reusing
        }
    }

    return self.objToValueName(obj);
}

inline fn printStmt(self: *Self, name_to_print: AST.Name) !void {
    if (self.runtime.associated_names.get(name_to_print.val)) |maybe_name| {
        if (maybe_name) |name| {
            if (name.load()) |port| {
                try Printing.tryPrint(self.runtime, self.runtime.gpa, port);
            } else {
                std.debug.print("<MOVED>\n", .{});
            }
        } else {
            std.debug.print("<EMPTY>\n", .{});
        }
    } else {
        std.debug.print("<UNDEFINED>\n", .{});
    }
}

inline fn freeStmt(self: *Self, names: []const AST.Name) !void {
    for (names) |wrapped_name| {
        const name = wrapped_name.val;
        if (self.runtime.associated_names.get(name)) |maybe_wire| {
            defer _ = self.runtime.associated_names.remove(name);
            if (maybe_wire) |wire| {
                try Builtin.Eraser.eraseValue(&self.main_core, .{ .name = wire });
            }
        } else {
            std.debug.print("Trying to free non-existent name {s}\n", .{name});
        }
    }
}

inline fn useStmt(self: *Self, import_path: []const u8) !void {
    const final_import_path = if (std.fs.path.isAbsolute(import_path)) try self.runtime.gpa.dupe(u8, import_path) else blk: {
        const dirname = std.fs.path.dirname(self.runtime.main_file.path).?;
        break :blk try std.fs.path.resolve(self.runtime.gpa, &.{ dirname, import_path });
    };
    defer self.runtime.gpa.free(final_import_path);

    try self.runtime.importer.import(final_import_path, self.runtime);
}

inline fn ruleStmt(self: *Self, rule: AST.Rule) !void {
    var diag: Diagnostic = .{};
    const compiled_rule = Instruction.compileRule(self.runtime, rule, &diag) catch |err| {
        if (Diagnostic.isHandledError(err)) {
            const message =
                try diag.getPrettyMessage(
                    self.runtime.main_file.contents,
                    self.runtime.main_file.tokens,
                    self.runtime.gpa,
                );
            defer self.runtime.gpa.free(message);
            std.debug.print("{s}", .{message});
            return error.CompilationError;
        } else {
            return err;
        }
    };
    if (BuildConfig.debug_printing.print_compiled_instructions) {
        try Instruction.debugPrintInstruction(self.runtime, compiled_rule[1]);
        const guard_size = 40;
        const guard: [guard_size]u8 = comptime @splat('=');
        std.debug.print("{s}\n", .{&guard});
    }
    if (compiled_rule[0] == .agents) {
        try self.runtime.rule_table.map.put(compiled_rule[0].agents, compiled_rule[1]);
    } else {
        try self.runtime.wildcard_table.put(compiled_rule[0].wildcard, compiled_rule[1]);
    }
}

inline fn prepareActivePair(self: *Self, ap: AST.ActivePair) !?Profiler.Interaction {
    const lhs = try self.objToValue(ap.lhs.val);
    const rhs = try self.objToValue(ap.rhs.val);
    const eq = EquationUnnormalized{ .lhs = lhs, .rhs = rhs };

    const normalized = Link.link(self.global_ctx.name_heap, eq.lhs, eq.rhs) orelse return null;

    try self.global_ctx.pushEquationNormalized(normalized);

    return .{
        .lhs = normalized.lhs.id,
        .rhs = normalized.rhs.id,
    };
}

inline fn execActivePairVmCore(self: *Self) !void {
    try self.main_core.eval();
}

inline fn execActivePairMultiCores(self: *Self) !void {
    // TODO:(kogora) implement warmup
    std.debug.assert(!self.cfg.warmup);
    if (self.cfg.warmup) {
        try self.main_core.eval();
        self.global_ctx.balanceEquations();
        return;
    }

    try self.vmode.m.eval();
}

inline fn execActivePairMode(self: *Self, mode: CoreMode) !void {
    switch (mode) {
        .singleThread => try self.execActivePairVmCore(),
        .multiThread => try self.execActivePairMultiCores(),
    }
}

inline fn execActivePair(self: *Self, mode: CoreMode) !void {
    try self.execActivePairMode(mode);
}

fn startCores(self: *Self) !void {
    if (self.cfg.getMode() != .multiThread) {
        return;
    }

    const m: *Multi = &self.vmode.m;
    log.info("starting {} core(s)", .{m.slots.len});

    try m.start();

    log.info("{} core(s) started", .{m.slots.len});
}

fn stopCores(self: *Self) void {
    if (self.cfg.getMode() != .multiThread) {
        return;
    }

    const m: *Multi = &self.vmode.m;
    log.info("stopping {} core(s)", .{m.slots.len});

    m.exit();

    log.info("{} core(s) stopped", .{m.slots.len});
}

fn printCoreStats(self: *Self) void {
    if (!BuildConfig.debug_printing.print_core_stats) return;

    var total = self.main_core.interactions;
    const slots: []Slot = switch (self.vmode) {
        .s => &.{},
        .m => |m| m.slots,
    };
    for (slots) |*slot| total += slot.core.interactions;

    printCoreStat("main", self.main_core.interactions, total);
    for (slots) |*slot| {
        var buf: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "{}", .{slot.rawId()}) catch unreachable;
        printCoreStat(name, slot.core.interactions, total);
    }
    std.debug.print("total: {} interactions\n", .{total});
}

fn printCoreStat(name: []const u8, interactions: u64, total: u64) void {
    const share = if (total == 0) 0 else @as(f64, @floatFromInt(interactions)) * 100 / @as(f64, @floatFromInt(total));
    std.debug.print("core-{s}: {} interactions ({d:.1}%)\n", .{ name, interactions, share });
}

pub fn runProgram(self: *Self, program: AST.Program) !void {
    defer self.printCoreStats();
    try self.startCores();
    defer self.stopCores();

    for (program.statements) |statement| {
        switch (statement.val) {
            .print_stmt => |name_to_print| try self.printStmt(name_to_print),
            .free_stmt => |names| try self.freeStmt(names),
            .use_stmt => |import_path| try self.useStmt(import_path),
            .rule => |rule| try self.ruleStmt(rule),
            .active_pair => |ap| {
                const interaction = try self.prepareActivePair(ap) orelse continue;
                self.profiler.startInteraction(interaction);
                try self.execActivePair(self.main_core.mode);
                self.profiler.endInteraction(.{
                    .agent_heap = self.global_ctx.agent_heap,
                    .name_heap = self.global_ctx.name_heap,
                });
            },
            else => unreachable,
        }
    }
}

test {
    _ = @import("mt/signals.zig");
    _ = @import("mt/multi.zig");
    _ = @import("mt/search_policy.zig");
}

const check_rule =
    \\Check(x, out) >< Go()
    \\| x == 1 => out ~ x
    \\| otherwise => out ~ x;
;

test "EmptyName requeues the equation and workers finish successive rounds" {
    const gpa = std.testing.allocator;
    const source = check_rule;
    const tokens = try AST.Lexer.tokenize(gpa, source);
    defer gpa.free(tokens);

    var parser = try AST.Parser.init(tokens, gpa, gpa);
    defer parser.deinit(gpa);
    const program = try parser.parseProgram();

    var runtime = try Runtime.init(gpa, gpa, .{
        .path = "test.in",
        .contents = source,
        .tokens = tokens,
    });
    defer runtime.deinit();

    var profiler = Profiler.init(&runtime, null, null);
    defer profiler.deinit();

    var vm = try VM.init(&runtime, .{ .cores_num = 2, .heap_size = 64 }, &profiler);
    defer vm.deinit();

    try vm.ruleStmt(program.statements[0].val.rule);
    const lhs_id = try runtime.agent_id_map.get("Check");
    const rhs_id = try runtime.agent_id_map.get("Go");

    try vm.startCores();
    defer vm.stopCores();

    const core = &vm.main_core;
    const fetcher = core.local_ctx.equation_fetcher;

    for (0..3) |_| {
        const name = try core.createEmptyName();
        const out = try core.createEmptyName();
        const lhs = try core.createAgent(lhs_id);
        lhs.ports[0] = .{ .name = name };
        lhs.ports[1] = .{ .name = out };
        const rhs = try core.createAgent(rhs_id);
        try vm.global_ctx.pushEquationNormalized(.{ .lhs = lhs, .rhs = rhs });

        // Drive the first attempt before signalling workers so the name
        // is guaranteed to be empty exactly once.
        try Interaction.evalEquation(core, fetcher.fetch().?);
        try std.testing.expect(out.load() == null);

        const number = try core.createNumberAgent(.{ .integer = 1 });
        try std.testing.expect(name.swap(.{ .agent = number }) == null);
        try vm.vmode.m.eval();

        try expectQueuesEmpty(&vm);
        try std.testing.expect(out.load().?.agent == number);
        core.local_ctx.freeOneName(out);
        core.local_ctx.freeOneAgent(number);

        for (vm.vmode.m.slots) |slot| {
            try std.testing.expect(!slot.sig_ch.isPending());
            try std.testing.expect(slot.ctrl.getState() == .applicant);
        }
    }
}

test "failed root publication returns the allocator error and joins all workers" {
    try testPublication(.root_failure);
}

test "failed publication during reduction aborts the round and joins all workers" {
    try testPublication(.urgent_failure);
}

test "late publication after a peer goes idle reduces both children once" {
    try testPublication(.late);
}

test "a peer processes the dependency of a requeued EmptyName" {
    try testPublication(.dependency);
}

fn testPublication(scenario: enum {
    root_failure,
    urgent_failure,
    late,
    dependency,
}) !void {
    const gpa = std.testing.allocator;
    const source: [:0]const u8 = switch (scenario) {
        .late => "(Add(b, 1), Add(c, 2)) ~ (1, 2);",
        .dependency => check_rule ++ "(Check(x, result), Add(x, 1)) ~ (Go(), 1);",
        .root_failure, .urgent_failure => "Add(Eraser(), 2) ~ 1;",
    };
    const tokens = try AST.Lexer.tokenize(gpa, source);
    defer gpa.free(tokens);

    var parser = try AST.Parser.init(tokens, gpa, gpa);
    defer parser.deinit(gpa);
    const program = try parser.parseProgram();

    var failing = std.testing.FailingAllocator.init(gpa, .{});
    const fail = scenario == .root_failure or scenario == .urgent_failure;
    const runtime_gpa = if (fail) failing.allocator() else gpa;
    var runtime = try Runtime.init(runtime_gpa, gpa, .{
        .path = "test.in",
        .contents = source,
        .tokens = tokens,
    });
    defer runtime.deinit();

    var profiler = Profiler.init(&runtime, null, null);
    defer profiler.deinit();

    var vm = try VM.init(&runtime, .{ .cores_num = 2, .heap_size = 64 }, &profiler);
    defer vm.deinit();

    var ready: std.Io.Event = .unset;
    var producer: SearchProbe = undefined;
    var peer: SearchProbe = undefined;
    const slots = vm.vmode.m.slots;
    var dependency: SearchProbe.Dependency = .{};

    switch (scenario) {
        .late => {
            producer.install(&slots[0], .{ .producer = &ready });
            peer.install(&slots[1], .{ .peer = &ready });
            try vm.runProgram(program);
            try std.testing.expectEqual(3, producer.taken + peer.taken);

            for ([_][]const u8{ "b", "c" }, [_]i32{ 2, 4 }) |key, expected| {
                const name = runtime.associated_names.get(key).?.?;
                const value = name.load() orelse return error.MissingChild;
                const actual = value.agent.ports[0].special.integer;
                try std.testing.expectEqual(expected, actual);
            }
        },
        .dependency => {
            producer.install(&slots[0], .{ .check = &dependency });
            peer.install(&slots[1], .{ .dependency = &dependency });
            try vm.runProgram(program);
            try std.testing.expect(dependency.queued.isSet());
            try std.testing.expect(dependency.resolved.isSet());
            try std.testing.expect(peer.taken > 0);
            try std.testing.expectEqual(4, producer.taken + peer.taken);
            const name = runtime.associated_names.get("result").?.?;
            const value = name.load() orelse return error.MissingResult;
            try std.testing.expectEqual(2, value.agent.ports[0].special.integer);
        },
        .root_failure => {
            failing.fail_index = failing.alloc_index;
            try std.testing.expectError(error.OutOfMemory, vm.runProgram(program));
        },
        .urgent_failure => {
            // Hold a peer in searching until CoreFailed triggers shutdown.
            producer.install(&slots[0], .{ .producer = &ready });
            peer.install(&slots[1], .{ .wait_for_kill = &ready });
            failing.fail_index = failing.alloc_index + 1;
            try std.testing.expectError(error.CoreFailed, vm.runProgram(program));
            try std.testing.expectEqual(1, peer.scans);
        },
    }

    try std.testing.expectEqual(fail, failing.has_induced_failure);
    try std.testing.expect(!vm.vmode.m.anyCoreThreadSpawned());

    for (vm.vmode.m.slots) |slot| {
        try std.testing.expect(slot.ctrl.getState() == .corpse);
    }

    try expectQueuesEmpty(&vm);
}

fn expectQueuesEmpty(vm: *const VM) !void {
    for (0..vm.vmode.m.slots.len) |index| {
        const fetcher = vm.global_ctx.fetcher.multi.getUser(index);
        try std.testing.expect(fetcher.fetch() == null);
    }
}

// Each worker owns its probe. Only events are shared. All actual queue
// operations still go through the VM's configured fetcher.
const SearchProbe = struct {
    const Fetcher = Runtime.EquationFetcher;
    const Equation = Types.Equation;
    const Error = std.mem.Allocator.Error;

    inner: Fetcher,
    scans: usize = 0,
    taken: usize = 0,
    mode: Mode,
    slot: *Slot,

    const Dependency = struct {
        queued: std.Io.Event = .unset,
        resolved: std.Io.Event = .unset,
    };

    const Mode = union(enum) {
        check: *Dependency,
        dependency: *Dependency,
        delay_success,
        producer: *std.Io.Event,
        peer: *std.Io.Event,
        wait_for_kill: *std.Io.Event,
    };

    fn install(self: *SearchProbe, slot: *Slot, mode: Mode) void {
        self.* = .{
            .inner = slot.core.local_ctx.equation_fetcher,
            .slot = slot,
            .mode = mode,
        };
        slot.core.local_ctx.equation_fetcher = .{
            .ptr = self,
            .vtable = &.{
                .fetch = fetch,
                .push = push,
                .pushUrgent = pushUrgent,
                .pushLazy = pushLazy,
            },
        };
    }

    fn fetch(ctx: *anyopaque) ?Equation {
        const self: *SearchProbe = @ptrCast(@alignCast(ctx));
        self.scans += 1;

        switch (self.mode) {
            .delay_success => {
                if (self.scans % BuildConfig.max_empty_scans != 0) return null;
            },
            .peer => |ready| {
                // A second assignment proves the first search went idle.
                if (self.scans > BuildConfig.max_empty_scans) ready.set(std.testing.io);
            },
            .wait_for_kill => |ready| {
                ready.set(std.testing.io);

                while (!self.slot.sig_ch.isPending()) std.atomic.spinLoopHint();
            },
            .dependency => |dep| {
                // The peer takes Add ahead of the lazy Check. Its next
                // scan starts only after Add has filled the missing name.
                if (self.scans == 1) {
                    dep.queued.waitUncancelable(std.testing.io);
                } else {
                    dep.resolved.set(std.testing.io);
                }
            },
            .producer, .check => {},
        }

        const eq = self.inner.fetch() orelse return null;
        self.taken += 1;
        return eq;
    }

    fn push(ctx: *anyopaque, eq: Equation) Error!void {
        const self: *SearchProbe = @ptrCast(@alignCast(ctx));

        if (self.mode == .producer) {
            self.mode.producer.waitUncancelable(std.testing.io);
        }

        try self.inner.push(eq);
    }

    fn pushUrgent(ctx: *anyopaque, eq: Equation) Error!void {
        const self: *SearchProbe = @ptrCast(@alignCast(ctx));
        self.mode.producer.waitUncancelable(std.testing.io);
        try self.inner.pushUrgent(eq);
    }

    fn pushLazy(ctx: *anyopaque, eq: Equation) Error!void {
        const self: *SearchProbe = @ptrCast(@alignCast(ctx));
        try self.inner.pushLazy(eq);

        const dep = self.mode.check;
        dep.queued.set(std.testing.io);
        dep.resolved.waitUncancelable(std.testing.io);
    }
};

test "success on the last scan resets the budget without another assignment" {
    const gpa = std.testing.allocator;
    var runtime = try Runtime.init(gpa, gpa, .{
        .path = "test.in",
        .contents = "",
        .tokens = &.{},
    });
    defer runtime.deinit();

    var profiler = Profiler.init(&runtime, null, null);
    defer profiler.deinit();
    var vm = try VM.init(&runtime, .{ .cores_num = 2, .heap_size = 64 }, &profiler);
    defer vm.deinit();

    const multi = &vm.vmode.m;
    // Only slot one is assigned, so it must steal the roots from slot zero.
    const slot = &multi.slots[1];
    var probe: SearchProbe = undefined;
    probe.install(slot, .delay_success);

    try multi.start();
    defer multi.exit();

    const eraser_id = Builtin.BuiltinNameMap.get("Eraser").?;

    for (0..2) |_| {
        const eraser = try vm.main_core.createAgent(eraser_id);
        const number = try vm.main_core.createNumberAgent(.{ .integer = 1 });
        try vm.global_ctx.pushEquationNormalized(.{ .lhs = eraser, .rhs = number });
    }

    // No coordinator is running to send additional assignments.
    for ([_]usize{ 3, 4 }) |budgets| {
        try slot.assign();

        while (true) {
            const heard = multi.bell.listen();

            if (try slot.stopped()) break;

            multi.bell.sleep(heard);
        }

        try expectQueuesEmpty(&vm);
        try std.testing.expectEqual(2, probe.taken);
        try std.testing.expectEqual(budgets * BuildConfig.max_empty_scans, probe.scans);
    }
}
