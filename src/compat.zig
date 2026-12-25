pub const net_counter = @import("compat/net_counter.zig");

const std = @import("std");
const runtime = @import("runtime");

const fs = @import("compat/fs.zig");
const process = @import("compat/process.zig");
const posix = @import("compat/posix.zig");
const sync = @import("compat/sync.zig");
const time = @import("compat/time.zig");
const format = @import("compat/format.zig");
const wakeup = @import("compat/wakeup.zig");

/// Compatibility facade kept stable while internals move to Zig 0.16 modules.
pub const Mutex = sync.Mutex;

pub fn io() std.Io {
    return runtime.io();
}

pub fn currentEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    return runtime.currentEnvMap(allocator);
}

pub fn emptyEnvMap(allocator: std.mem.Allocator) std.process.Environ.Map {
    return .init(allocator);
}

pub fn getEnvVarOwned(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    return runtime.getEnvVarOwned(allocator, key);
}

pub fn minimalWindowsEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    var env = emptyEnvMap(allocator);
    errdefer env.deinit();

    const keys = [_][]const u8{
        "SystemRoot",
        "WINDIR",
        "ComSpec",
        "PATH",
        "PATHEXT",
        "TEMP",
        "TMP",
        "USERPROFILE",
        "APPDATA",
        "LOCALAPPDATA",
    };
    for (&keys) |key| {
        const value = getEnvVarOwned(allocator, key) catch continue;
        defer allocator.free(value);
        try env.put(key, value);
    }
    return env;
}

pub const readFileAlloc = fs.readFileAlloc;
pub const selfExePathAlloc = fs.selfExePathAlloc;
pub const statFile = fs.statFile;
pub const openFile = fs.openFile;
pub const openFileAbsolute = fs.openFileAbsolute;
pub const createFileAbsolute = fs.createFileAbsolute;
pub const openDir = fs.openDir;
pub const renameAbsolute = fs.renameAbsolute;
pub const deleteFileAbsolute = fs.deleteFileAbsolute;
pub const copyFileAbsolute = fs.copyFileAbsolute;
pub const private_file_permissions = fs.private_file_permissions;
pub const executable_file_permissions = fs.executable_file_permissions;
pub const readLinkAbsolute = fs.readLinkAbsolute;
pub const FileWriter = fs.FileWriter;
pub const fileWriter = fs.fileWriter;
pub const readAll = fs.readAll;
pub const readSmallFile = fs.readSmallFile;

/// Decode errno from a raw `std.os.linux.*` syscall return value.
/// `std.posix.errno` always reports `.SUCCESS` for those, because its `rc == -1`
/// test can never hold for a `usize`. See `compat/posix.zig` for the full story.
pub const rawErrno = posix.rawErrno;
pub const closeFd = posix.closeFd;
pub const writeFdOnce = posix.writeFdOnce;
pub const pipe = posix.pipe;
pub const socket = posix.socket;
pub const sendTo = posix.sendTo;
pub const recvFrom = posix.recvFrom;
pub const fork = posix.fork;
pub const dup2 = posix.dup2;
pub const execveZ = posix.execveZ;
pub const WaitPidResult = posix.WaitPidResult;
pub const waitPid = posix.waitPid;
pub const setsid = posix.setsid;
pub const killChild = posix.killChild;

pub const RunOutputResult = process.RunOutputResult;
pub const WindowsProcessHandles = process.WindowsProcessHandles;
pub const WindowsPipedChild = process.WindowsPipedChild;
pub const WindowsOutputChild = process.WindowsOutputChild;
pub const runOutputIgnoreStderr = process.runOutputIgnoreStderr;
pub const runOutputWindows = process.runOutputWindows;
pub const spawnWindowsPiped = process.spawnWindowsPiped;
pub const spawnWindowsInheritStdin = process.spawnWindowsInheritStdin;
pub const waitWindowsProcess = process.waitWindowsProcess;
pub const terminateWindowsProcess = process.terminateWindowsProcess;
pub const closeWindowsProcessHandles = process.closeWindowsProcessHandles;
pub const runIgnoreOutput = process.runIgnoreOutput;

pub const sleep = time.sleep;
pub const unixTimestamp = time.unixTimestamp;
pub const milliTimestamp = time.milliTimestamp;
pub const nanoTimestamp = time.nanoTimestamp;
pub const monotonicMilliTimestamp = time.monotonicMilliTimestamp;
pub const monotonicNanoTimestamp = time.monotonicNanoTimestamp;
pub const monotonicSeconds = time.monotonicSeconds;
pub const Wakeup = wakeup.Wakeup;
pub const initShutdownSignal = wakeup.initShutdownSignal;
pub const notifyShutdownFromSignal = wakeup.notifyShutdownFromSignal;
pub const waitShutdownMs = wakeup.waitShutdownMs;
pub const shutdownReadFd = wakeup.shutdownReadFd;
pub const isShutdownRequested = wakeup.isShutdownRequested;
pub const resetShutdownSignalForTest = wakeup.resetShutdownSignalForTest;
pub const isShutdownSignaled = isShutdownRequested;
pub const CivilDate = time.CivilDate;
pub const civilFromTimestamp = time.civilFromTimestamp;

pub const appendPrint = format.appendPrint;
pub const NicListSyntax = format.NicListSyntax;
pub const csvMatches = format.csvMatches;
pub const globMatch = format.globMatch;
pub const utf16BufLen = format.utf16BufLen;
