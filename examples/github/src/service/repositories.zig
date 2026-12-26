//! RepositoryService of the GitHub-style service: repositories, over the store of `store.zig` and
//! the replies of `storage.zig`. Each handler takes the service's storage, which `Service(App)` passes.
const std = @import("std");
const connect = @import("connect_zig").connect;
const rpc = @import("connect_zig").connect_colibri;
const github = @import("github");
const store_file = @import("store.zig");
const storage_file = @import("storage.zig");
const constants = @import("constants.zig");
const Storage = storage_file.Storage;
const users = store_file.users;

pub fn repository_message(entry: *const store_file.Repository) github.Repository {
    return .{
        .id = entry.id,
        .owner = users[entry.owner],
        .name = entry.name,
        .full_name = entry.full_name,
        .description = entry.description,
        .visibility = entry.visibility,
        .topics = .of(entry.topics[0..entry.topics_len]),
        .open_issues_count = entry.open_issues,
        .created_at = .{ .seconds = entry.created_seconds },
    };
}

pub fn get_repository(storage: *Storage, request: *const rpc.Request(github.GetRepositoryRequest), response: *rpc.Response(github.Repository)) ?connect.RpcError {
    const index = switch (storage_file.visible_repository(storage, &request.any, request.message.owner, request.message.name)) {
        .index => |index| index,
        .failure => |failure| return failure,
    };
    response.message = repository_message(&storage.store.repositories[index]);
    return null;
}

pub fn list_repositories(storage: *Storage, request: *const rpc.Request(github.ListRepositoriesRequest), response: *rpc.Response(github.ListRepositoriesResponse)) ?connect.RpcError {
    const asked = &request.message;
    const owner = user_named(asked.owner) orelse return storage_file.not_found(storage, "User", "{s}", .{asked.owner});
    const page = switch (storage_file.page_of(storage, asked.page_size, asked.page_token)) {
        .page => |page| page,
        .failure => |failure| return failure,
    };
    const viewer = storage_file.caller(&request.any);
    var total: usize = 0;
    var count: usize = 0;
    for (storage.store.repositories[0..storage.store.repositories_len]) |*entry| {
        if (entry.owner != owner) continue;
        if (entry.visibility == .visibility_private and viewer != owner) continue;
        if (total >= page.offset and count < page.size) {
            storage.repositories[count] = repository_message(entry);
            count += 1;
        }
        total += 1;
    }
    response.message = .{ .repositories = .of(storage.repositories[0..count]), .next_page_token = page.next_token(storage, total) };
    return null;
}

pub fn create_repository(storage: *Storage, request: *const rpc.Request(github.CreateRepositoryRequest), response: *rpc.Response(github.Repository)) ?connect.RpcError {
    const asked = &request.message;
    // `Auth(App, true)` let the call through, so its token names a user.
    const owner = storage_file.caller(&request.any).?;
    if (!valid_name(asked.name)) return storage_file.bad_field(storage, "name", name_rule);
    if (storage.store.repository(users[owner].login, asked.name) != null) {
        const detail: github.AlreadyExists = .{ .resource_type = "Repository", .resource_name = asked.name };
        return storage_file.detailed(storage, .already_exists, "name already exists on this account", github.AlreadyExists, &detail);
    }
    const entry = storage.store.add_repository(owner, asked) catch |failure| return storage_file.store_failure(storage, failure, "topics");
    response.message = repository_message(entry);
    return null;
}

const name_rule = std.fmt.comptimePrint("use at most {d} letters, digits, '.', '-' and '_'", .{constants.name_len_max});

/// A name GitHub would take: letters, digits, '.', '-' and '_', and neither "." nor "..".
fn valid_name(name: []const u8) bool {
    if (name.len == 0 or name.len > constants.name_len_max) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |octet| {
        if (!std.ascii.isAlphanumeric(octet) and octet != '.' and octet != '-' and octet != '_') return false;
    }
    return true;
}

fn user_named(login: []const u8) ?usize {
    for (users, 0..) |user, index| {
        if (std.mem.eql(u8, user.login, login)) return index;
    }
    return null;
}

const testing = std.testing;

test "a repository name takes letters, digits, '.', '-' and '_'" {
    try testing.expect(valid_name("hello-world"));
    try testing.expect(valid_name("connect_zig.v2"));
    try testing.expect(!valid_name(""));
    try testing.expect(!valid_name(".."));
    try testing.expect(!valid_name("a/b"));
    try testing.expect(!valid_name("a b"));
}
