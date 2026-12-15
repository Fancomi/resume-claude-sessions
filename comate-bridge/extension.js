'use strict';
const fs = require('node:fs');
const path = require('node:path');
const vscode = require('vscode');
const { startServer } = require('./lib/server');
let bridge;

function canonicalWorkspaceRoots() {
  return (vscode.workspace.workspaceFolders || []).map(folder => {
    const fsPath = folder.uri.fsPath;
    try { return fs.realpathSync(fsPath); } catch { return path.resolve(fsPath); }
  });
}

async function activate(context) {
  // idev (a VS Code fork) does not expose VSCODE_IPC_HOOK_CLI in the
  // extension host. Fall back to a per-extension-host identity; the client
  // routes by the workspace roots recorded in the metadata file instead.
  const ipcHook = process.env.VSCODE_IPC_HOOK_CLI
    || `idev-window-${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2)}`;
  bridge = await startServer({
    ipcHook,
    workspaceRoots: canonicalWorkspaceRoots(),
    windowFocused: !!vscode.window.state?.focused,
    createTerminal: async ({ name, cwd, command }) => {
      const terminal = vscode.window.createTerminal({ name, cwd });
      terminal.sendText(command, true);
      terminal.show(false);
    },
    logger: console,
  });
  context.subscriptions.push({ dispose: () => bridge?.close() });
  if (typeof vscode.window.onDidChangeWindowState === 'function') {
    context.subscriptions.push(vscode.window.onDidChangeWindowState(state => {
      bridge?.updateMetadata({ focused: !!state.focused });
    }));
  }
}

async function deactivate() { if (bridge) await bridge.close(); }
module.exports = { activate, deactivate };
