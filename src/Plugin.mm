// Plugin.mm — the plugin contract: menu commands, docking registration, the
// open-from-GitHub flow (Contents API → local cache → NPPM_DOOPEN) and
// push-on-save (NPPN_FILESAVED → confirmation → PUT). Every entry point
// catches everything: a plugin failure must never take Nextpad++ down.

#import <Cocoa/Cocoa.h>

#include "Scintilla.h"  // before the plugin header, or SCNotification is incomplete
#include "NppPluginInterfaceMac.h"
#include "GHRV.h"

#define PLUGIN_NAME "GitHub Repo Viewer"
// The install folder / dylib name — docking + session restore key on it.
#define PLUGIN_MODULE "GitHubRepoViewer"
#ifndef GHRV_VERSION
#define GHRV_VERSION "0.0.0"
#endif

NppData nppData;
static const int NB_FUNC = 6;
static FuncItem funcItem[NB_FUNC];
enum { ItemShow = 0, ItemRefresh = 1, ItemSettings = 2, ItemDisableSep = 3,
       ItemIssues = 4, ItemAbout = 5 };

static GHPanelView *sPanel;
static uint64_t sPanelHandle;

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}

static void fail(NSException *e) {
    NSLog(@"GitHubRepoViewer: %@ %@", e.name, e.reason);
}

#define SAFE(body) @try { body; } @catch (NSException *e) { fail(e); }

static void setStatus(NSString *text) {
    npp(NPPM_SETSTATUSBAR, STATUSBAR_DOC_TYPE, (intptr_t)text.UTF8String);
}

// ── open a repo file: fetch → cache → open tab → remember the mapping ───────

static void openRepoFile(NSString *owner, NSString *repo, NSString *branch,
                         NSString *path) {
    [sPanel showStatus:[NSString stringWithFormat:@"Opening %@…", path.lastPathComponent]];
    ghApiFetchFile(owner, repo, branch, path,
                   ^(NSData *bytes, NSString *sha, NSString *error) {
        if (!bytes) {
            [sPanel showStatus:@""];
            NSAlert *a = [NSAlert new];
            a.messageText = @"GitHub Repo Viewer";
            a.informativeText = [NSString stringWithFormat:@"Could not open %@ — %@",
                                 path, error ?: @"unknown error"];
            [a runModal];
            ghrvTrace(@"open_error %@/%@ %@: %@", owner, repo, path, error);
            return;
        }
        NSString *local = ghrvCachePathFor(owner, repo, branch, path);
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:local.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:nil];
        if (![bytes writeToFile:local atomically:YES]) {
            [sPanel showStatus:@"Could not write the cache file."];
            return;
        }
        GHMapping *m = [GHMapping new];
        m.owner = owner;
        m.repo = repo;
        m.branch = branch;
        m.path = path;
        m.sha = sha;
        ghrvSetMapping(local, m);
        npp(NPPM_DOOPEN, 0, (intptr_t)local.UTF8String);
        [sPanel showStatus:[NSString stringWithFormat:@"%@/%@ · %@", owner, repo, path]];
        ghrvTrace(@"opened %@/%@ %@ -> %@", owner, repo, path, local);
    });
}

// ── push on save ────────────────────────────────────────────────────────────

static void pushFile(NSString *filePath, GHMapping *m) {
    NSData *bytes = [NSData dataWithContentsOfFile:filePath];
    if (!bytes) return;
    setStatus([NSString stringWithFormat:@"GitHub: pushing %@…", m.path]);
    ghApiPushFile(m, bytes, ^(NSString *newSha, NSString *error) {
        if (error) {
            setStatus(@"");
            NSAlert *a = [NSAlert new];
            a.messageText = @"Push failed";
            BOOL conflict = [error containsString:@"409"] ||
                            [error rangeOfString:@"does not match"
                                         options:NSCaseInsensitiveSearch].length > 0;
            a.informativeText = [NSString stringWithFormat:
                @"%@/%@ — %@\n\n%@%@", m.owner, m.repo, m.path, error,
                conflict ? @"\n\nThe file changed on GitHub since it was opened. "
                           @"Reopen it from the panel to get the latest version, "
                           @"then apply your edit again." : @""];
            a.alertStyle = NSAlertStyleCritical;
            [a runModal];
            ghrvTrace(@"push_error %@/%@ %@: %@", m.owner, m.repo, m.path, error);
            return;
        }
        if (newSha.length) {
            m.sha = newSha;
            ghrvSetMapping(filePath, m);
        }
        setStatus([NSString stringWithFormat:@"GitHub: pushed %@/%@ · %@",
                   m.owner, m.repo, m.path]);
        ghrvTrace(@"pushed %@/%@ %@ sha %@", m.owner, m.repo, m.path, newSha);
    });
}

static void handleSaved(uintptr_t bufferId) {
    char buf[4096] = {0};
    intptr_t len = npp(NPPM_GETFULLPATHFROMBUFFERID, bufferId, (intptr_t)buf);
    if (len <= 0 || !buf[0]) return;
    NSString *path = [NSString stringWithUTF8String:buf];
    GHMapping *m = ghrvMappingForPath(path);
    if (!m) return;
    ghrvTrace(@"saved_mapped %@ -> %@/%@ %@", path, m.owner, m.repo, m.path);

    if (ghrvGetBool(@"confirmPush", YES)) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"Push to GitHub?";
        a.informativeText = [NSString stringWithFormat:
            @"Commit the saved file to %@/%@ (branch %@):\n%@",
            m.owner, m.repo, m.branch.length ? m.branch : @"default", m.path];
        [a addButtonWithTitle:@"Push"];
        [a addButtonWithTitle:@"Not Now"];
        a.showsSuppressionButton = YES;
        a.suppressionButton.title = @"Always push without asking";
        NSModalResponse r = [a runModal];
        if (a.suppressionButton.state == NSControlStateValueOn) {
            ghrvSetBool(@"confirmPush", NO);
            ghrvSettingsSave();
        }
        if (r != NSAlertFirstButtonReturn) {
            setStatus(@"GitHub: save not pushed");
            ghrvTrace(@"push_declined %@", m.path);
            return;
        }
    }
    pushFile(path, m);
}

// ── panel ───────────────────────────────────────────────────────────────────

static void openSettings();

static GHPanelView *thePanel() {
    if (!sPanel) {
        sPanel = [GHPanelView new];
        sPanel.onOpenFile = ^(NSString *owner, NSString *repo, NSString *branch,
                              NSString *path) {
            SAFE(openRepoFile(owner, repo, branch, path))
        };
        sPanel.onOpenLocalFile = ^(NSString *path) {
            SAFE(npp(NPPM_DOOPEN, 0, (intptr_t)path.UTF8String))
        };
        sPanel.onOpenSettings = ^{
            SAFE(openSettings())
        };
    }
    return sPanel;
}

// Registered through the macOS panel family (NPPM_DMM_REGISTERPANEL), the
// way NppMarkdownPanel does it — NOT through NPPM_DMMREGASDCKDLG. The
// Windows-named registration always carries a dock-side hint (CONT_LEFT is
// 0, so even a zero uMask reads as "left"), and the host's remembered-side
// store encodes "right" as key-absent — so a hint-carrying panel moved to
// the right dock snaps back to its hint side at every launch. Hint-less
// registration keeps both dock sides remembered.
static void showPanel() {
    GHPanelView *p = thePanel();
    if (!sPanelHandle) {
        intptr_t h = npp(NPPM_DMM_REGISTERPANEL, (uintptr_t)(__bridge void *)p,
                         (intptr_t)PLUGIN_NAME);
        if (h > 0) {
            sPanelHandle = (uint64_t)h;
            // Session-restore metadata: a panel visible at quit reopens at
            // the next launch via this plain open command.
            NppPanelInfo info;
            info.moduleName = PLUGIN_MODULE;
            info.cmdIndex = ItemShow;
            npp(NPPM_DMM_SETPANELINFO, (uintptr_t)sPanelHandle, (intptr_t)&info);
        }
    }
    if (sPanelHandle)
        npp(NPPM_DMM_SHOWPANEL, (uintptr_t)sPanelHandle, 0);
    ghrvTrace(@"panel_shown");
}

static void openSettings() {
    if (ghrvRunSettingsDialog()) {
        ghrvTrace(@"settings_saved");
        if (sPanel) [sPanel noteTokenChanged];
    }
}

static void showIssues() {
    ghrvSetStr(@"view", @"issues");
    ghrvSettingsSave();
    if (sPanel) [sPanel noteViewChanged];
    showPanel();
}

static void about() {
    NSAlert *a = [NSAlert new];
    a.messageText = @"About GitHub Repo Viewer";
    a.informativeText =
        @"GitHub Repo Viewer " GHRV_VERSION "\n\n"
        @"Browse every repository your token can access, open files, and push "
        @"edits back on save — no clone, no git. The Issues view lists all open "
        @"issues of the configured organizations, grouped by repository.\n\n"
        @"Set a Personal Access Token in Settings (stored in the Keychain).\n"
        @"macOS port of github.com/ufoptg/GitHubRepoViewer (AGPL-3.0).";
    [a runModal];
}

static void cmdShow()     { SAFE(showPanel()) }
static void cmdRefresh()  { SAFE(showPanel(); [thePanel() refresh]) }
static void cmdSettings() { SAFE(openSettings()) }
static void cmdIssues()   { SAFE(showIssues()) }
static void cmdAbout()    { SAFE(about()) }

// ── notifications ───────────────────────────────────────────────────────────

static void onNotify(SCNotification *n) {
    switch (n->nmhdr.code) {
        case NPPN_FILESAVED:
            handleSaved((uintptr_t)n->nmhdr.idFrom);
            break;
        case NPPN_SHUTDOWN:
            ghrvSettingsSave();
            break;
    }
}

// ── plugin contract ─────────────────────────────────────────────────────────

extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;

    char configDir[4096] = {0};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(configDir), (intptr_t)configDir);
    NSString *root = configDir[0] ? [NSString stringWithUTF8String:configDir] : @"/tmp";
    ghrvSettingsSetPath([[root stringByAppendingPathComponent:@PLUGIN_MODULE]
                         stringByAppendingPathComponent:@"settings.json"].UTF8String);
    ghrvAdoptTokenFromSettings();

    int idx = 0;
    auto addItem = [&](const char *name, PFUNCPLUGINCMD func) {
        strlcpy(funcItem[idx]._itemName, name, NPP_MENU_ITEM_SIZE);
        funcItem[idx]._pFunc = func;
        funcItem[idx]._init2Check = false;
        funcItem[idx]._pShKey = nullptr;
        idx++;
    };
    addItem("Show GitHub Panel", cmdShow);      // 0
    addItem("Refresh", cmdRefresh);             // 1
    addItem("Settings...", cmdSettings);        // 2
    addItem("", nullptr);                       // 3 ---
    addItem("Show Issues", cmdIssues);          // 4
    addItem("About", cmdAbout);                 // 5
}

extern "C" NPP_EXPORT const char *getName() {
    return PLUGIN_NAME;
}

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = NB_FUNC;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    SAFE(onNotify(n))
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}
