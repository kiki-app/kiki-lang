//! Host-neutral semantic rendering protocol.
//!
//! The language owns this vocabulary. Editors, static renderers, and runners may choose different
//! pixels and capability policy, but they consume the same finite values and return the same
//! revisioned identities. No source positions, editor views, frame rows, DOM, or storage commands
//! belong here.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Freshness = enum(u8) {
    fresh,
    stale,
    running,
    blocked,
    failed,
};

/// A runtime action belongs to one evaluated producer generation. Ordinary task actions use the
/// semantic slot assigned by the runtime's depth-first view walk; the reserved value addresses the
/// whole task.
pub const ActionRef = struct {
    producer: u128,
    revision: u64,
    action: u32,

    pub const whole_task = std.math.maxInt(u32);
};

/// A control writes to a semantic binding rather than hidden text or a renderer-owned callback.
/// The producer revision rejects a submission racing recomputation.
pub const BindingRef = struct {
    producer: u128,
    revision: u64,
    kind: Kind,
    key: []const u8 = "",

    pub const Kind = enum(u8) {
        parameter,
        stdin,
        /// A source seat: the key is the decorated literal's atom, echoed opaquely by the
        /// host and re-resolved (and re-authorized) by the editor before any edit is planned.
        seat,
        /// A cell of a table literal, seated in the table's own text: the key is the cell's
        /// atom. There is no producer; the write is typed from the checked literal at the atom.
        cell,
    };
};

/// What a control submits to: the binding it writes or the action it runs. A flow control and a
/// control seated in a text row carry the same reference. `write` and `parse` are its one text
/// form, for a host that holds the reference as an opaque token and hands it back.
pub const ControlRef = union(enum) {
    none,
    binding: BindingRef,
    action: ActionRef,

    pub fn write(self: ControlRef, writer: *std.Io.Writer) !void {
        switch (self) {
            .none => {},
            .binding => |binding| try writer.print("{s} {d} {d} {s}", .{
                @tagName(binding.kind),
                binding.producer,
                binding.revision,
                binding.key,
            }),
            .action => |action| try writer.print("action {d} {d} {d}", .{ action.producer, action.revision, action.action }),
        }
    }

    /// Null for text `write` did not produce. A binding's key borrows from `text`.
    pub fn parse(text: []const u8) ?ControlRef {
        var rest = text;
        const word = takeWord(&rest) orelse return null;
        const producer = std.fmt.parseInt(u128, takeWord(&rest) orelse return null, 10) catch return null;
        const revision = std.fmt.parseInt(u64, takeWord(&rest) orelse return null, 10) catch return null;
        if (std.mem.eql(u8, word, "action")) {
            const action = std.fmt.parseInt(u32, rest, 10) catch return null;
            return .{ .action = .{ .producer = producer, .revision = revision, .action = action } };
        }
        const kind = std.meta.stringToEnum(BindingRef.Kind, word) orelse return null;
        return .{ .binding = .{ .producer = producer, .revision = revision, .kind = kind, .key = rest } };
    }

    // The next space-delimited word; what follows its space is left in `rest`.
    fn takeWord(rest: *[]const u8) ?[]const u8 {
        const end = std.mem.findScalar(u8, rest.*, ' ') orelse return null;
        defer rest.* = rest.*[end + 1 ..];
        return rest.*[0..end];
    }
};

test "a control reference survives its text form" {
    const refs = [_]ControlRef{
        .{ .binding = .{ .producer = 1 << 100, .revision = 7, .kind = .parameter, .key = "rate limit" } },
        .{ .binding = .{ .producer = 0, .revision = 0, .kind = .cell, .key = "42" } },
        .{ .binding = .{ .producer = 3, .revision = 9, .kind = .stdin } },
        .{ .action = .{ .producer = 5, .revision = 2, .action = ActionRef.whole_task } },
    };
    for (refs) |ref| {
        var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer text.deinit();
        try ref.write(&text.writer);
        try std.testing.expectEqualDeep(ref, ControlRef.parse(text.written()).?);
    }
    try std.testing.expectEqual(null, ControlRef.parse(""));
    try std.testing.expectEqual(null, ControlRef.parse("literal 42"));
    try std.testing.expectEqual(null, ControlRef.parse("action 1 2 x"));
}

/// A command interpreted by the source document's editor mode. Unlike a runtime action reference,
/// it names mode-owned behavior that has no compiler cell identity.
pub const SourceCommand = struct {
    id: []const u8,
    payload: []const u8 = "",
};

pub const SourceBinding = struct {
    command: SourceCommand,
    key: []const u8,
};

/// An embedder extension kept engine-side for chrome capabilities that are not source-mode or
/// language-runtime actions. Hosts never serialize it into DOM command strings.
pub const HostCommand = struct {
    id: []const u8,
    payload: []const u8 = "",
};

pub const HostBinding = struct {
    command: HostCommand,
    key: []const u8,
};

pub const Binding = union(enum) {
    none,
    runtime: BindingRef,
    source: SourceBinding,
    host: HostBinding,
};

pub const Action = union(enum) {
    none,
    runtime: ActionRef,
    source: SourceCommand,
    host: HostCommand,
};

/// Status tone is smaller than an editor's text-style vocabulary. Structural marks
/// such as bold/code/callout are Flow elements; status emphasis only communicates semantic state.
pub const Tone = enum(u8) {
    plain,
    low,
    invalid,
};

/// A finite semantic value surface. It is one atomic document attachment; a host owns responsive
/// layout and native control interiors. Node identity is preorder within one content revision.
pub const Flow = struct {
    version: u64 = 0,
    nodes: []const Node = &.{},

    pub const NodeId = u32;
    pub const ContainerKind = enum(u8) { col, row, grid };
    pub const TargetKind = enum(u8) { none, url, workspace };

    pub const Node = struct {
        content: Content,

        pub const Content = union(enum) {
            container: Container,
            element: Element,
            leaf: Leaf,
            attachment: Attachment,
        };

        pub const Container = struct {
            kind: ContainerKind,
            // grid: preferred track count; col/row: zero. Responsive collapse is host policy.
            tracks: u32 = 0,
            children: []const Node = &.{},
        };

        pub const Element = struct {
            kind: ElementKind,
            parameter: []const u8 = "",
            target_kind: TargetKind = .none,
            // Heading level. Other elements keep zero.
            level: u32 = 0,
            // Space-separated semantic theme tokens.
            tags: []const u8 = "",
            children: []const Node = &.{},
        };

        /// A typed child owned by the enclosing Flow payload. The node carries no bytes, runtime
        /// pointers, or renderer instructions; every consumer resolves the same indexed child.
        pub const Attachment = struct {
            kind: Kind,
            index: u32,

            pub const Kind = enum(u8) { table, block };
        };
    };

    pub const ElementKind = enum(u8) {
        none,
        bold,
        italic,
        /// Semantic source code: `parameter` names the language, the flattened child text is the
        /// source, and consumers highlight it through kiki-highlight. Renders as a block card.
        code,
        dim,
        underline,
        strikethrough,
        link,
        bullet,
        ordered,
        heading,
        callout,
        field,
        disabled,
        confirm,
        image,
        /// The inline code chip: typography only, no language. Appended so existing wire
        /// indices keep their meaning.
        backtick,
        /// Semantic tones: status color the theme owns (success green, warning amber, danger
        /// red, info blue). Appended so existing wire indices keep their meaning.
        success,
        warning,
        danger,
        info,
    };

    pub const Leaf = struct {
        kind: Kind,
        label: []const u8,
        detail: []const u8 = "",
        tone: Tone = .plain,
        action: Action = .none,
        binding: Binding = .none,
        // Feedback belongs to the action leaf that produced it.
        feedback: []const Node = &.{},

        pub const Kind = enum(u8) {
            button,
            status,
            input,
            // A string input that keeps line breaks: several lines or paragraphs of text.
            area,
            toggle,
            choice,
            slider,
            date,
            // A bare task value. Interactive hosts paint it like a button; text export retains
            // the language's canonical `[task]` projection instead of inventing a label.
            task,
            // Explicit-submit message composer (e.g. a reply or prompt) that may attach workspace
            // files cited by path. Produced by host annotations, not language values.
            message,
        };

        /// Typed view over `detail`'s wire encoding, keeping `detail: []const u8` wire-compatible.
        pub const Detail = union(enum) {
            none,
            text: []const u8,
            choice: ChoiceDetail,
            slider: SliderDetail,
        };

        pub const ChoiceDetail = struct {
            raw: []const u8,

            pub const Option = struct {
                value: []const u8,
                label: []const u8,
            };

            pub const Iterator = struct {
                raw: []const u8,
                rest: ?[]const u8,

                pub fn next(self: *Iterator) ?Option {
                    const bytes = self.rest orelse return null;
                    if (bytes.len == 0 and self.raw.len == 0) {
                        self.rest = null;
                        return null;
                    }
                    const line = if (std.mem.findScalar(u8, bytes, '\n')) |nl| blk: {
                        self.rest = bytes[nl + 1 ..];
                        break :blk bytes[0..nl];
                    } else blk: {
                        self.rest = null;
                        break :blk bytes;
                    };
                    if (std.mem.findScalar(u8, line, '\t')) |sep| {
                        return .{ .value = line[0..sep], .label = line[sep + 1 ..] };
                    }
                    return .{ .value = line, .label = line };
                }
            };

            pub fn iterator(self: ChoiceDetail) Iterator {
                return .{ .raw = self.raw, .rest = self.raw };
            }

            pub fn displayLabel(self: ChoiceDetail, canonical: []const u8) []const u8 {
                var it = self.iterator();
                while (it.next()) |opt| {
                    if (std.mem.eql(u8, opt.value, canonical)) return opt.label;
                }
                return canonical;
            }
        };

        pub const SliderDetail = struct {
            min: []const u8,
            max: []const u8,
            step: []const u8,

            pub fn parse(raw: []const u8) SliderDetail {
                var it = std.mem.splitScalar(u8, raw, '\n');
                return .{
                    .min = it.next() orelse "",
                    .max = it.next() orelse "",
                    .step = it.next() orelse "any",
                };
            }
        };

        pub fn typedDetail(self: Leaf) Detail {
            return switch (self.kind) {
                .choice => .{ .choice = .{ .raw = self.detail } },
                .slider => .{ .slider = SliderDetail.parse(self.detail) },
                else => if (self.detail.len == 0) .none else .{ .text = self.detail },
            };
        }

        pub fn eql(a: Leaf, b: Leaf) bool {
            return a.kind == b.kind and
                std.mem.eql(u8, a.label, b.label) and
                std.mem.eql(u8, a.detail, b.detail) and
                a.tone == b.tone and
                actionEql(a.action, b.action) and
                bindingEql(a.binding, b.binding) and
                nodesEql(a.feedback, b.feedback);
        }
    };

    pub fn nodeCount(nodes: []const Node) usize {
        var count: usize = 0;
        for (nodes) |node| {
            count += 1;
            count += nodeCount(childrenOf(node));
        }
        return count;
    }

    /// Whether the nodes render nothing at all: no text, control, image, code card or attachment,
    /// only empty text under styling and structure (`""`, `dim ""`, `col [(dim "")]`). Such a
    /// value takes no space where a page places it: "else nothing" is how a page leaves a
    /// conditional line out.
    pub fn showsNothing(nodes: []const Node) bool {
        for (nodes) |node| switch (node.content) {
            .attachment => return false,
            .container => |container| if (!showsNothing(container.children)) return false,
            .element => |element| switch (element.kind) {
                .image, .code => return false,
                else => if (!showsNothing(element.children)) return false,
            },
            .leaf => |leaf| if (leaf.kind != .status or leaf.label.len != 0 or leaf.feedback.len != 0) return false,
        };
        return true;
    }

    pub fn hasInteractive(nodes: []const Node) bool {
        for (nodes) |node| switch (node.content) {
            .container => |container| if (hasInteractive(container.children)) return true,
            .element => |element| if (hasInteractive(element.children)) return true,
            .leaf => |leaf| {
                if (leaf.kind != .status) return true;
                if (hasInteractive(leaf.feedback)) return true;
            },
            .attachment => |attachment| if (attachment.kind == .table) return true,
        };
        return false;
    }

    pub fn nodeAt(self: Flow, target: NodeId) ?*const Node {
        var next: NodeId = 0;
        return findNode(self.nodes, target, &next);
    }

    fn findNode(nodes: []const Node, target: NodeId, next: *NodeId) ?*const Node {
        for (nodes) |*node| {
            const current = next.*;
            next.* += 1;
            if (current == target) return node;
            if (findNode(childrenOf(node.*), target, next)) |found| return found;
        }
        return null;
    }

    /// A node's children in the pre-order numbering `nodeAt` and rows use.
    pub fn childrenOf(node: Node) []const Node {
        return switch (node.content) {
            .container => |container| container.children,
            .element => |element| element.children,
            .leaf => |leaf| leaf.feedback,
            .attachment => &.{},
        };
    }

    pub fn nodesEql(a: []const Node, b: []const Node) bool {
        if (a.len != b.len) return false;
        for (a, b) |left_node, right_node| switch (left_node.content) {
            .container => |left| {
                if (right_node.content != .container) return false;
                const right = right_node.content.container;
                if (left.kind != right.kind or left.tracks != right.tracks) return false;
                if (!nodesEql(left.children, right.children)) return false;
            },
            .element => |left| {
                if (right_node.content != .element) return false;
                const right = right_node.content.element;
                if (left.kind != right.kind or left.target_kind != right.target_kind or left.level != right.level) return false;
                if (!std.mem.eql(u8, left.parameter, right.parameter) or !std.mem.eql(u8, left.tags, right.tags)) return false;
                if (!nodesEql(left.children, right.children)) return false;
            },
            .leaf => |left| {
                if (right_node.content != .leaf or !left.eql(right_node.content.leaf)) return false;
            },
            .attachment => |left| {
                if (right_node.content != .attachment or
                    !std.meta.eql(left, right_node.content.attachment)) return false;
            },
        };
        return true;
    }

    pub fn deinit(self: *Flow, allocator: Allocator) void {
        freeNodes(allocator, self.nodes);
        self.* = undefined;
    }

    pub fn freeNodes(allocator: Allocator, nodes: []const Node) void {
        for (nodes) |node| freeNode(allocator, node);
        allocator.free(nodes);
    }

    pub fn freeNode(allocator: Allocator, node: Node) void {
        switch (node.content) {
            .container => |container| freeNodes(allocator, container.children),
            .element => |element| {
                freeSlice(allocator, element.parameter);
                freeSlice(allocator, element.tags);
                freeNodes(allocator, element.children);
            },
            .leaf => |leaf| {
                freeSlice(allocator, leaf.label);
                freeSlice(allocator, leaf.detail);
                freeAction(allocator, leaf.action);
                freeBinding(allocator, leaf.binding);
                freeNodes(allocator, leaf.feedback);
            },
            .attachment => {},
        }
    }

    pub fn clone(self: Flow, allocator: Allocator) !Flow {
        return .{ .version = self.version, .nodes = try dupNodes(allocator, self.nodes) };
    }

    pub fn dupNodes(allocator: Allocator, nodes: []const Node) Allocator.Error![]Node {
        const out = try allocator.alloc(Node, nodes.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |node| freeNode(allocator, node);
            allocator.free(out);
        }
        for (nodes, 0..) |node, index| {
            out[index] = try dupNode(allocator, node);
            built += 1;
        }
        return out;
    }

    pub fn cloneLeaf(allocator: Allocator, leaf: Leaf) Allocator.Error!Leaf {
        return (try dupNode(allocator, .{ .content = .{ .leaf = leaf } })).content.leaf;
    }

    fn dupNode(allocator: Allocator, node: Node) Allocator.Error!Node {
        return switch (node.content) {
            .container => |container| .{ .content = .{ .container = .{
                .kind = container.kind,
                .tracks = container.tracks,
                .children = try dupNodes(allocator, container.children),
            } } },
            .element => |element| blk: {
                const parameter = try dupSlice(allocator, element.parameter);
                errdefer freeSlice(allocator, parameter);
                const tags = try dupSlice(allocator, element.tags);
                errdefer freeSlice(allocator, tags);
                const children = try dupNodes(allocator, element.children);
                break :blk .{ .content = .{ .element = .{
                    .kind = element.kind,
                    .parameter = parameter,
                    .target_kind = element.target_kind,
                    .level = element.level,
                    .tags = tags,
                    .children = children,
                } } };
            },
            .leaf => |leaf| blk: {
                const label = try dupSlice(allocator, leaf.label);
                errdefer freeSlice(allocator, label);
                const detail = try dupSlice(allocator, leaf.detail);
                errdefer freeSlice(allocator, detail);
                const action = try dupAction(allocator, leaf.action);
                errdefer freeAction(allocator, action);
                const binding = try dupBinding(allocator, leaf.binding);
                errdefer freeBinding(allocator, binding);
                const feedback = try dupNodes(allocator, leaf.feedback);
                break :blk .{ .content = .{ .leaf = .{
                    .kind = leaf.kind,
                    .label = label,
                    .detail = detail,
                    .tone = leaf.tone,
                    .action = action,
                    .binding = binding,
                    .feedback = feedback,
                } } };
            },
            .attachment => |attachment| .{ .content = .{ .attachment = attachment } },
        };
    }

    /// Stable semantic fingerprint for keyed surface replacement. Renderer geometry is excluded.
    pub fn fingerprint(self: Flow, base: u64) u64 {
        var hasher = std.hash.Wyhash.init(base);
        hashNodes(&hasher, self.nodes);
        return hasher.final();
    }

    fn hashNodes(hasher: *std.hash.Wyhash, nodes: []const Node) void {
        for (nodes) |node| switch (node.content) {
            .container => |container| {
                hasher.update(&.{ 0xc0, @backingInt(container.kind) });
                hasher.update(std.mem.asBytes(&container.tracks));
                hashNodes(hasher, container.children);
                hasher.update(&.{0xc1});
            },
            .element => |element| {
                hasher.update(&.{ 0xe0, @backingInt(element.kind), @backingInt(element.target_kind) });
                hasher.update(std.mem.asBytes(&element.level));
                hashBytes(hasher, element.parameter);
                hashBytes(hasher, element.tags);
                hashNodes(hasher, element.children);
                hasher.update(&.{0xe1});
            },
            .leaf => |leaf| {
                hasher.update(&.{ 0x1f, @backingInt(leaf.kind), @backingInt(leaf.tone) });
                hashBytes(hasher, leaf.label);
                hashBytes(hasher, leaf.detail);
                hashAction(hasher, leaf.action);
                hashBinding(hasher, leaf.binding);
                hashNodes(hasher, leaf.feedback);
                hasher.update(&.{0x2f});
            },
            .attachment => |attachment| {
                hasher.update(&.{ 0xa0, @backingInt(attachment.kind) });
                hasher.update(std.mem.asBytes(&attachment.index));
                hasher.update(&.{0xa1});
            },
        };
    }
};

fn actionEql(a: Action, b: Action) bool {
    return switch (a) {
        .none => b == .none,
        .runtime => |left| b == .runtime and std.meta.eql(left, b.runtime),
        .source => |left| b == .source and
            std.mem.eql(u8, left.id, b.source.id) and
            std.mem.eql(u8, left.payload, b.source.payload),
        .host => |left| b == .host and
            std.mem.eql(u8, left.id, b.host.id) and
            std.mem.eql(u8, left.payload, b.host.payload),
    };
}

fn bindingEql(a: Binding, b: Binding) bool {
    return switch (a) {
        .none => b == .none,
        .runtime => |left| b == .runtime and left.producer == b.runtime.producer and
            left.revision == b.runtime.revision and left.kind == b.runtime.kind and
            std.mem.eql(u8, left.key, b.runtime.key),
        .source => |left| b == .source and std.mem.eql(u8, left.key, b.source.key) and
            std.mem.eql(u8, left.command.id, b.source.command.id) and
            std.mem.eql(u8, left.command.payload, b.source.command.payload),
        .host => |left| b == .host and std.mem.eql(u8, left.key, b.host.key) and
            std.mem.eql(u8, left.command.id, b.host.command.id) and
            std.mem.eql(u8, left.command.payload, b.host.command.payload),
    };
}

fn dupSlice(allocator: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    return if (bytes.len > 0) try allocator.dupe(u8, bytes) else "";
}

fn freeSlice(allocator: Allocator, bytes: []const u8) void {
    if (bytes.len > 0) allocator.free(bytes);
}

fn dupAction(allocator: Allocator, action: Action) Allocator.Error!Action {
    return switch (action) {
        .none => .none,
        .runtime => |value| .{ .runtime = value },
        .source => |value| blk: {
            const id = try dupSlice(allocator, value.id);
            errdefer freeSlice(allocator, id);
            const payload = try dupSlice(allocator, value.payload);
            break :blk .{ .source = .{ .id = id, .payload = payload } };
        },
        .host => |value| blk: {
            const id = try dupSlice(allocator, value.id);
            errdefer freeSlice(allocator, id);
            const payload = try dupSlice(allocator, value.payload);
            break :blk .{ .host = .{ .id = id, .payload = payload } };
        },
    };
}

fn freeAction(allocator: Allocator, action: Action) void {
    switch (action) {
        .none, .runtime => {},
        .source => |value| {
            freeSlice(allocator, value.id);
            freeSlice(allocator, value.payload);
        },
        .host => |value| {
            freeSlice(allocator, value.id);
            freeSlice(allocator, value.payload);
        },
    }
}

fn dupBinding(allocator: Allocator, binding: Binding) Allocator.Error!Binding {
    return switch (binding) {
        .none => .none,
        .runtime => |value| .{ .runtime = .{
            .producer = value.producer,
            .revision = value.revision,
            .kind = value.kind,
            .key = try dupSlice(allocator, value.key),
        } },
        .source => |value| blk: {
            const id = try dupSlice(allocator, value.command.id);
            errdefer freeSlice(allocator, id);
            const payload = try dupSlice(allocator, value.command.payload);
            errdefer freeSlice(allocator, payload);
            const key = try dupSlice(allocator, value.key);
            break :blk .{ .source = .{
                .command = .{ .id = id, .payload = payload },
                .key = key,
            } };
        },
        .host => |value| blk: {
            const id = try dupSlice(allocator, value.command.id);
            errdefer freeSlice(allocator, id);
            const payload = try dupSlice(allocator, value.command.payload);
            errdefer freeSlice(allocator, payload);
            const key = try dupSlice(allocator, value.key);
            break :blk .{ .host = .{
                .command = .{ .id = id, .payload = payload },
                .key = key,
            } };
        },
    };
}

fn freeBinding(allocator: Allocator, binding: Binding) void {
    switch (binding) {
        .none => {},
        .runtime => |value| freeSlice(allocator, value.key),
        .source => |value| {
            freeSlice(allocator, value.command.id);
            freeSlice(allocator, value.command.payload);
            freeSlice(allocator, value.key);
        },
        .host => |value| {
            freeSlice(allocator, value.command.id);
            freeSlice(allocator, value.command.payload);
            freeSlice(allocator, value.key);
        },
    }
}

fn hashAction(hasher: *std.hash.Wyhash, action: Action) void {
    switch (action) {
        .none => hasher.update(&.{0}),
        .runtime => |value| {
            hasher.update(&.{1});
            hasher.update(std.mem.asBytes(&value.producer));
            hasher.update(std.mem.asBytes(&value.revision));
            hasher.update(std.mem.asBytes(&value.action));
        },
        .source => |value| {
            hasher.update(&.{2});
            hashBytes(hasher, value.id);
            hashBytes(hasher, value.payload);
        },
        .host => |value| {
            hasher.update(&.{3});
            hashBytes(hasher, value.id);
            hashBytes(hasher, value.payload);
        },
    }
}

fn hashBinding(hasher: *std.hash.Wyhash, binding: Binding) void {
    switch (binding) {
        .none => hasher.update(&.{0}),
        .runtime => |value| {
            hasher.update(&.{ 1, @backingInt(value.kind) });
            hasher.update(std.mem.asBytes(&value.producer));
            hasher.update(std.mem.asBytes(&value.revision));
            hashBytes(hasher, value.key);
        },
        .source => |value| {
            hasher.update(&.{2});
            hashBytes(hasher, value.command.id);
            hashBytes(hasher, value.command.payload);
            hashBytes(hasher, value.key);
        },
        .host => |value| {
            hasher.update(&.{3});
            hashBytes(hasher, value.command.id);
            hashBytes(hasher, value.command.payload);
            hashBytes(hasher, value.key);
        },
    }
}

fn hashBytes(hasher: *std.hash.Wyhash, bytes: []const u8) void {
    const len: u64 = @intCast(bytes.len);
    hasher.update(std.mem.asBytes(&len));
    hasher.update(bytes);
}

test "flow owns one tree and resolves revision-local identity" {
    const feedback = [_]Flow.Node{.{ .content = .{ .leaf = .{
        .kind = .status,
        .label = "Done",
    } } }};
    const children = [_]Flow.Node{
        .{ .content = .{ .leaf = .{
            .kind = .button,
            .label = "Run",
            .tone = .low,
            .action = .{ .runtime = .{ .producer = 7, .revision = 9, .action = 2 } },
            .feedback = &feedback,
        } } },
        .{ .content = .{ .element = .{
            .kind = .image,
            .parameter = "photo.gif",
            .target_kind = .workspace,
        } } },
        .{ .content = .{ .attachment = .{
            .kind = .table,
            .index = 3,
        } } },
    };
    const nodes = [_]Flow.Node{.{ .content = .{ .container = .{
        .kind = .row,
        .children = &children,
    } } }};

    const original = Flow{ .nodes = &nodes };
    var copy = try original.clone(std.testing.allocator);
    defer copy.deinit(std.testing.allocator);
    try std.testing.expect(Flow.nodesEql(&nodes, copy.nodes));
    try std.testing.expect(copy.nodeAt(0).?.content == .container);
    try std.testing.expectEqualStrings("Run", copy.nodeAt(1).?.content.leaf.label);
    try std.testing.expectEqualStrings("Done", copy.nodeAt(2).?.content.leaf.label);
    try std.testing.expectEqual(Flow.TargetKind.workspace, copy.nodeAt(3).?.content.element.target_kind);
    try std.testing.expectEqual(Flow.Node.Attachment.Kind.table, copy.nodeAt(4).?.content.attachment.kind);
    try std.testing.expectEqual(@as(u32, 3), copy.nodeAt(4).?.content.attachment.index);
    try std.testing.expect(copy.nodeAt(5) == null);
    try std.testing.expectEqual(original.fingerprint(11), copy.fingerprint(11));
}

test "flow keeps source and host command extensions semantically distinct" {
    const nodes = [_]Flow.Node{
        .{ .content = .{ .leaf = .{
            .kind = .button,
            .label = "Run source",
            .action = .{ .source = .{ .id = "mode/run", .payload = "source" } },
        } } },
        .{ .content = .{ .leaf = .{
            .kind = .button,
            .label = "Run host",
            .action = .{ .host = .{ .id = "app/run", .payload = "host" } },
        } } },
        .{ .content = .{ .leaf = .{
            .kind = .input,
            .label = "",
            .binding = .{ .source = .{
                .command = .{ .id = "mode/submit", .payload = "source" },
                .key = "answer",
            } },
        } } },
        .{ .content = .{ .leaf = .{
            .kind = .input,
            .label = "",
            .binding = .{ .host = .{
                .command = .{ .id = "app/submit", .payload = "host" },
                .key = "answer",
            } },
        } } },
    };
    const original = Flow{ .nodes = &nodes };
    var copy = try original.clone(std.testing.allocator);
    defer copy.deinit(std.testing.allocator);

    try std.testing.expect(Flow.nodesEql(original.nodes, copy.nodes));
    try std.testing.expect(copy.nodeAt(0).?.content.leaf.action == .source);
    try std.testing.expect(copy.nodeAt(1).?.content.leaf.action == .host);
    try std.testing.expect(copy.nodeAt(2).?.content.leaf.binding == .source);
    try std.testing.expect(copy.nodeAt(3).?.content.leaf.binding == .host);

    const source_only = [_]Flow.Node{nodes[0]};
    const host_same_bytes = [_]Flow.Node{.{ .content = .{ .leaf = .{
        .kind = .button,
        .label = "Run source",
        .action = .{ .host = .{ .id = "mode/run", .payload = "source" } },
    } } }};
    try std.testing.expect(!Flow.nodesEql(&source_only, &host_same_bytes));
    try std.testing.expect((Flow{ .nodes = &source_only }).fingerprint(0) !=
        (Flow{ .nodes = &host_same_bytes }).fingerprint(0));
}
