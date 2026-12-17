// Panel.mm — the docked panel: one view with underlined-word Repositories |
// Issues tabs, a shared filter field, a sort control (Issues view only),
// Refresh and Settings buttons, and a status line.
// Repositories is the Windows plugin's lazy tree (expand loads a folder via
// the Contents API, double-click opens a file). Issues is the macOS addition:
// every open issue of the configured organizations/users, grouped by
// repository, with GitHub-colored label chips, relative ages and comment
// counts. Everything is async; a generation counter per fetch kind drops
// stale results. The settings dialog at the bottom.

#include "GHRV.h"

// ── small helpers ───────────────────────────────────────────────────────────

static NSColor *hexColor(NSString *hex) {
    if (hex.length != 6) return NSColor.systemGrayColor;
    unsigned v = 0;
    if (![[NSScanner scannerWithString:hex] scanHexInt:&v]) return NSColor.systemGrayColor;
    return [NSColor colorWithSRGBRed:((v >> 16) & 0xFF) / 255.0
                               green:((v >> 8) & 0xFF) / 255.0
                                blue:(v & 0xFF) / 255.0
                               alpha:1];
}

static bool isDarkAppearance(NSView *v) {
    NSAppearanceName name = [v.effectiveAppearance
        bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua,
                                            NSAppearanceNameDarkAqua]];
    return [name isEqualToString:NSAppearanceNameDarkAqua];
}

static NSImage *symbol(NSString *name) {
    return [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
}

static void copyString(NSString *s) {
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:(s ?: @"") forType:NSPasteboardTypeString];
}

// ── repo tree nodes ─────────────────────────────────────────────────────────

@interface GHNode : NSObject
@property(nonatomic, copy) NSString *owner, *repoName, *branch, *path, *name;
@property(nonatomic) BOOL isDir, isRepo, loaded, loading, isNote;
@property(nonatomic, strong) NSMutableArray<GHNode *> *children;  // note node while !loaded
@end
@implementation GHNode
@end

static GHNode *noteNode(NSString *text) {
    GHNode *n = [GHNode new];
    n.isNote = YES;
    n.name = text;
    return n;
}

// ── issue row view: #num  title  [chips…]  (right: 💬n · age) ────────────────

@interface GHIssueCellView : NSView
@property(nonatomic, strong) GHIssue *issue;
- (void)configure:(GHIssue *)issue;
@end

@implementation GHIssueCellView {
    NSImageView *_icon;
    NSTextField *_num, *_title, *_meta;
    NSMutableArray<NSTextField *> *_chips;
    NSMutableArray<NSNumber *> *_chipWidths;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    _icon = [NSImageView new];
    _icon.image = symbol(@"record.circle");
    [self addSubview:_icon];
    _num = [NSTextField labelWithString:@""];
    _num.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    _num.textColor = NSColor.secondaryLabelColor;
    [self addSubview:_num];
    _title = [NSTextField labelWithString:@""];
    _title.font = [NSFont systemFontOfSize:11];
    _title.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addSubview:_title];
    _meta = [NSTextField labelWithString:@""];
    _meta.font = [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightRegular];
    _meta.textColor = NSColor.tertiaryLabelColor;
    _meta.alignment = NSTextAlignmentRight;
    [self addSubview:_meta];
    _chips = [NSMutableArray new];
    _chipWidths = [NSMutableArray new];
    return self;
}

- (void)configure:(GHIssue *)issue {
    self.issue = issue;
    bool dark = isDarkAppearance(self);
    // GitHub's open-issue green.
    _icon.contentTintColor = dark ? hexColor(@"3fb950") : hexColor(@"1a7f37");
    _num.stringValue = [NSString stringWithFormat:@"#%ld", (long)issue.number];
    _title.stringValue = issue.title ?: @"";
    NSString *age = ghrvRelativeAge(issue.updatedAt, [NSDate date]);
    _meta.stringValue = issue.comments > 0
        ? [NSString stringWithFormat:@"💬%ld · %@", (long)issue.comments, age] : age;
    self.toolTip = [NSString stringWithFormat:@"%@ #%ld — %@\nby %@",
                    issue.repoFullName, (long)issue.number, issue.title, issue.author];

    for (NSTextField *c in _chips) [c removeFromSuperview];
    [_chips removeAllObjects];
    [_chipWidths removeAllObjects];
    NSFont *chipFont = [NSFont systemFontOfSize:9 weight:NSFontWeightMedium];
    NSUInteger shown = MIN(issue.labels.count, (NSUInteger)3);
    for (NSUInteger i = 0; i < shown + (issue.labels.count > shown ? 1 : 0); i++) {
        NSString *text;
        NSColor *bg, *fg, *border = nil;
        if (i < shown) {
            GHLabel *l = issue.labels[i];
            text = l.name;
            NSColor *c = hexColor(l.hex);
            if (dark) {
                // GitHub dark-mode style: tinted pill, glowing text.
                CGFloat h, s, b, a;
                [[c colorUsingColorSpace:NSColorSpace.sRGBColorSpace]
                    getHue:&h saturation:&s brightness:&b alpha:&a];
                bg = [c colorWithAlphaComponent:0.22];
                border = [c colorWithAlphaComponent:0.45];
                fg = [NSColor colorWithHue:h saturation:MIN(s, 0.6)
                                brightness:MAX(b, 0.9) alpha:1];
            } else {
                bg = c;
                double lum = ghrvHexLuminance(l.hex);
                fg = lum > 0.55 ? [NSColor colorWithWhite:0.08 alpha:1]
                                : NSColor.whiteColor;
                // Near-white labels (GitHub's "wontfix" is ffffff) vanish on a
                // light panel without GitHub's hairline border.
                if (lum > 0.8) border = [NSColor colorWithWhite:0 alpha:0.18];
            }
        } else {
            text = [NSString stringWithFormat:@"+%lu",
                    (unsigned long)(issue.labels.count - shown)];
            bg = [NSColor colorWithWhite:0.5 alpha:0.18];
            fg = NSColor.secondaryLabelColor;
        }
        NSTextField *chip = [NSTextField labelWithString:text];
        chip.font = chipFont;
        chip.alignment = NSTextAlignmentCenter;
        chip.lineBreakMode = NSLineBreakByTruncatingTail;
        chip.textColor = fg;
        chip.wantsLayer = YES;
        chip.layer.backgroundColor = bg.CGColor;
        chip.layer.cornerRadius = 7;
        chip.layer.masksToBounds = YES;
        if (border) {
            chip.layer.borderColor = border.CGColor;
            chip.layer.borderWidth = 1;
        }
        CGFloat w = ceil([text sizeWithAttributes:@{NSFontAttributeName: chipFont}].width) + 12;
        [_chipWidths addObject:@(MIN(w, 110))];
        [_chips addObject:chip];
        [self addSubview:chip];
    }
    [self setNeedsLayout:YES];
    [self layoutSubtreeIfNeeded];
}

- (void)layout {
    [super layout];
    CGFloat H = self.bounds.size.height, W = self.bounds.size.width;
    CGFloat x = 2;
    _icon.frame = NSMakeRect(x, (H - 13) / 2, 13, 13);
    x += 18;
    [_num sizeToFit];
    CGFloat numW = _num.frame.size.width;
    _num.frame = NSMakeRect(x, (H - _num.frame.size.height) / 2, numW, _num.frame.size.height);
    x += numW + 6;
    [_meta sizeToFit];
    CGFloat metaW = _meta.frame.size.width;
    CGFloat metaX = MAX(x, W - metaW - 6);
    _meta.frame = NSMakeRect(metaX, (H - _meta.frame.size.height) / 2,
                             MAX(0, W - metaX - 6), _meta.frame.size.height);

    CGFloat avail = metaX - 8 - x;
    CGFloat chipsW = 0;
    for (NSNumber *w in _chipWidths) chipsW += w.doubleValue + 4;
    // Title keeps at least 40% of the row; chips vanish right-to-left if tight.
    NSUInteger visibleChips = _chips.count;
    while (visibleChips && chipsW > avail * 0.6) {
        visibleChips--;
        chipsW -= _chipWidths[visibleChips].doubleValue + 4;
    }
    [_title sizeToFit];
    CGFloat titleW = MIN(_title.frame.size.width, MAX(0, avail - chipsW));
    _title.frame = NSMakeRect(x, (H - _title.frame.size.height) / 2, titleW,
                              _title.frame.size.height);
    x += titleW + 6;
    for (NSUInteger i = 0; i < _chips.count; i++) {
        NSTextField *chip = _chips[i];
        chip.hidden = i >= visibleChips;
        if (chip.hidden) continue;
        CGFloat w = _chipWidths[i].doubleValue;
        chip.frame = NSMakeRect(x, (H - 14) / 2, w, 14);
        x += w + 4;
    }
}
@end

// ── repo-group row view for the issues outline ──────────────────────────────

@interface GHGroupCellView : NSView
- (void)configure:(GHIssueGroup *)group;
@end

@implementation GHGroupCellView {
    NSImageView *_icon;
    NSTextField *_name, *_count;
}
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    _icon = [NSImageView new];
    _icon.image = symbol(@"book.closed");
    _icon.contentTintColor = NSColor.secondaryLabelColor;
    [self addSubview:_icon];
    _name = [NSTextField labelWithString:@""];
    _name.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    _name.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addSubview:_name];
    _count = [NSTextField labelWithString:@""];
    _count.font = [NSFont monospacedDigitSystemFontOfSize:9 weight:NSFontWeightMedium];
    _count.textColor = NSColor.secondaryLabelColor;
    _count.alignment = NSTextAlignmentCenter;
    _count.wantsLayer = YES;
    _count.layer.backgroundColor = [NSColor colorWithWhite:0.5 alpha:0.18].CGColor;
    _count.layer.cornerRadius = 7;
    _count.layer.masksToBounds = YES;
    [self addSubview:_count];
    return self;
}
- (void)configure:(GHIssueGroup *)group {
    _name.stringValue = group.repoFullName ?: @"";
    _count.stringValue = [NSString stringWithFormat:@"%lu", (unsigned long)group.issues.count];
    self.toolTip = group.repoFullName;
    [self setNeedsLayout:YES];
}
- (void)layout {
    [super layout];
    CGFloat H = self.bounds.size.height, W = self.bounds.size.width;
    _icon.frame = NSMakeRect(2, (H - 13) / 2, 13, 13);
    [_count sizeToFit];
    CGFloat cw = MAX(_count.frame.size.width + 10, 20);
    [_name sizeToFit];
    CGFloat nameW = MIN(_name.frame.size.width, W - 20 - cw - 14);
    _name.frame = NSMakeRect(20, (H - _name.frame.size.height) / 2, MAX(0, nameW),
                             _name.frame.size.height);
    _count.frame = NSMakeRect(24 + nameW, (H - 14) / 2, cw, 14);
}
@end

// ── underlined-word tab bar (Repositories | Issues) ─────────────────────────
// Website-style tabs: plain words, the active one emphasized and carrying an
// accent-colored underline; inactive ones are gray. Slot widths are measured
// at the selected (semibold) weight so switching tabs never shifts layout.

@interface GHTabBar : NSView
@property(nonatomic) NSInteger selectedIndex;
@property(nonatomic, copy) void (^onChange)(NSInteger index);
- (instancetype)initWithTitles:(NSArray<NSString *> *)titles;
@end

@implementation GHTabBar {
    NSArray<NSButton *> *_buttons;
    NSArray<NSNumber *> *_widths;
    NSView *_underline;
}

static const CGFloat kTabGap = 16, kTabBarHeight = 20;

- (instancetype)initWithTitles:(NSArray<NSString *> *)titles {
    self = [super initWithFrame:NSZeroRect];
    NSFont *bold = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    NSMutableArray *buttons = [NSMutableArray new];
    NSMutableArray *widths = [NSMutableArray new];
    for (NSUInteger i = 0; i < titles.count; i++) {
        NSButton *b = [NSButton buttonWithTitle:titles[i] target:self
                                         action:@selector(tabClicked:)];
        b.bordered = NO;
        b.tag = (NSInteger)i;
        [buttons addObject:b];
        [widths addObject:@(ceil([titles[i] sizeWithAttributes:
                                  @{NSFontAttributeName: bold}].width) + 2)];
        [self addSubview:b];
    }
    _buttons = buttons;
    _widths = widths;
    _underline = [NSView new];
    _underline.wantsLayer = YES;
    [self addSubview:_underline];
    [self applySelection];
    return self;
}

- (NSSize)intrinsicContentSize {
    CGFloat w = 0;
    for (NSNumber *n in _widths) w += n.doubleValue;
    if (_widths.count) w += kTabGap * (_widths.count - 1);
    return NSMakeSize(w, kTabBarHeight);
}

- (void)setSelectedIndex:(NSInteger)selectedIndex {
    _selectedIndex = selectedIndex;
    [self applySelection];
}

- (void)applySelection {
    for (NSButton *b in _buttons) {
        BOOL sel = b.tag == _selectedIndex;
        b.attributedTitle = [[NSAttributedString alloc]
            initWithString:b.title
                attributes:@{
                    NSFontAttributeName:
                        [NSFont systemFontOfSize:11
                                          weight:sel ? NSFontWeightSemibold
                                                     : NSFontWeightRegular],
                    NSForegroundColorAttributeName:
                        sel ? NSColor.labelColor : NSColor.secondaryLabelColor,
                }];
    }
    [self setNeedsLayout:YES];
}

- (void)tabClicked:(NSButton *)sender {
    if (sender.tag == _selectedIndex) return;
    self.selectedIndex = sender.tag;
    if (_onChange) _onChange(sender.tag);
}

- (void)layout {
    [super layout];
    CGFloat x = 0;
    for (NSButton *b in _buttons) {
        CGFloat w = _widths[(NSUInteger)b.tag].doubleValue;
        b.frame = NSMakeRect(x, 3, w, kTabBarHeight - 3);
        if (b.tag == _selectedIndex) _underline.frame = NSMakeRect(x, 0, w, 2);
        x += w + kTabGap;
    }
    _underline.layer.backgroundColor = NSColor.controlAccentColor.CGColor;
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self setNeedsLayout:YES];  // re-resolve the accent CGColor
}
@end

// ── the panel ───────────────────────────────────────────────────────────────

@interface GHPanelView () <NSOutlineViewDataSource, NSOutlineViewDelegate,
                           NSSearchFieldDelegate> {
    GHTabBar *_tabs;
    NSSearchField *_search;
    NSButton *_refreshBtn, *_gearBtn, *_sortBtn;
    NSScrollView *_repoScroll, *_issueScroll;
    NSOutlineView *_repoOutline, *_issueOutline;
    NSTextField *_status;

    NSArray<GHRepo *> *_allRepos;
    NSMutableArray<GHNode *> *_roots;
    BOOL _reposFetched, _reposLoading;
    int _repoGen;

    NSArray<GHIssue *> *_allIssues;
    NSArray<GHIssueGroup *> *_groups;
    NSInteger _issueTotal;
    BOOL _issuesFetched, _issuesLoading;
    NSString *_issueError;
    int _issueGen;
}
@end

@implementation GHPanelView

- (instancetype)init {
    self = [super initWithFrame:NSMakeRect(0, 0, 320, 600)];
    if (!self) return nil;
    _roots = [NSMutableArray new];
    _allIssues = @[];
    _groups = @[];

    _tabs = [[GHTabBar alloc] initWithTitles:@[@"Repositories", @"Issues"]];
    _tabs.selectedIndex =
        [ghrvGetStr(@"view", @"repos") isEqualToString:@"issues"] ? 1 : 0;
    __weak GHPanelView *weakSelf = self;
    _tabs.onChange = ^(NSInteger idx) { (void)idx; [weakSelf viewTabChanged]; };
    _tabs.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_tabs];

    _refreshBtn = [NSButton buttonWithImage:symbol(@"arrow.clockwise")
                                     target:self action:@selector(refreshClicked:)];
    _refreshBtn.bezelStyle = NSBezelStyleTexturedRounded;
    _refreshBtn.toolTip = @"Refresh";
    _refreshBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_refreshBtn];

    _sortBtn = [NSButton buttonWithImage:symbol(@"arrow.up.arrow.down")
                                  target:self action:@selector(sortClicked:)];
    _sortBtn.bezelStyle = NSBezelStyleTexturedRounded;
    _sortBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_sortBtn];
    [self updateSortTooltip];

    _gearBtn = [NSButton buttonWithImage:symbol(@"gearshape")
                                  target:self action:@selector(gearClicked:)];
    _gearBtn.bezelStyle = NSBezelStyleTexturedRounded;
    _gearBtn.toolTip = @"Settings";
    _gearBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_gearBtn];

    _search = [NSSearchField new];
    _search.placeholderString = @"Filter";
    _search.font = [NSFont systemFontOfSize:11];
    _search.delegate = self;
    _search.translatesAutoresizingMaskIntoConstraints = NO;
    ((NSSearchFieldCell *)_search.cell).sendsSearchStringImmediately = YES;
    _search.stringValue = ghrvGetStr(self.viewKeyForFilter, @"");
    [self addSubview:_search];

    _repoOutline = [self makeOutline];
    _repoScroll = [self makeScrollFor:_repoOutline];
    _issueOutline = [self makeOutline];
    _issueOutline.indentationPerLevel = 6;
    _issueScroll = [self makeScrollFor:_issueOutline];
    [self addSubview:_repoScroll];
    [self addSubview:_issueScroll];

    _status = [NSTextField labelWithString:@""];
    _status.font = [NSFont systemFontOfSize:10];
    _status.textColor = NSColor.secondaryLabelColor;
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    _status.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_status];

    for (NSScrollView *sv in @[_repoScroll, _issueScroll]) {
        [NSLayoutConstraint activateConstraints:@[
            [sv.topAnchor constraintEqualToAnchor:_search.bottomAnchor constant:4],
            [sv.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [sv.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [sv.bottomAnchor constraintEqualToAnchor:_status.topAnchor constant:-2],
        ]];
    }
    [NSLayoutConstraint activateConstraints:@[
        [_tabs.topAnchor constraintEqualToAnchor:self.topAnchor constant:6],
        [_tabs.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
        [_gearBtn.centerYAnchor constraintEqualToAnchor:_tabs.centerYAnchor],
        [_gearBtn.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-6],
        [_refreshBtn.centerYAnchor constraintEqualToAnchor:_tabs.centerYAnchor],
        [_refreshBtn.trailingAnchor constraintEqualToAnchor:_gearBtn.leadingAnchor constant:-4],
        [_sortBtn.centerYAnchor constraintEqualToAnchor:_tabs.centerYAnchor],
        [_sortBtn.trailingAnchor constraintEqualToAnchor:_refreshBtn.leadingAnchor constant:-4],
        [_search.topAnchor constraintEqualToAnchor:_tabs.bottomAnchor constant:5],
        [_search.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:6],
        [_search.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-6],
        [_status.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
        [_status.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-6],
        [_status.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-3],
    ]];

    [self applyViewChoice];
    return self;
}

- (NSOutlineView *)makeOutline {
    NSOutlineView *o = [NSOutlineView new];
    o.headerView = nil;
    o.rowHeight = 20;
    o.allowsMultipleSelection = NO;
    o.autoresizesOutlineColumn = NO;
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"main"];
    col.resizingMask = NSTableColumnAutoresizingMask;
    [o addTableColumn:col];
    o.outlineTableColumn = col;
    o.dataSource = self;
    o.delegate = self;
    o.target = self;
    o.doubleAction = @selector(rowDoubleClicked:);
    o.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
    NSMenu *menu = [NSMenu new];
    menu.delegate = (id<NSMenuDelegate>)self;
    o.menu = menu;
    return o;
}

- (NSScrollView *)makeScrollFor:(NSOutlineView *)o {
    NSScrollView *sv = [NSScrollView new];
    sv.documentView = o;
    sv.hasVerticalScroller = YES;
    sv.hasHorizontalScroller = NO;
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    return sv;
}

// ── view switching, filter persistence ──────────────────────────────────────

- (BOOL)issuesMode { return _tabs.selectedIndex == 1; }

- (NSString *)viewKeyForFilter {
    return self.issuesMode ? @"issuesFilter" : @"filter";
}

- (void)viewTabChanged {
    ghrvSetStr(@"view", self.issuesMode ? @"issues" : @"repos");
    ghrvSettingsSave();
    _search.stringValue = ghrvGetStr(self.viewKeyForFilter, @"");
    [self applyViewChoice];
}

- (void)applyViewChoice {
    _repoScroll.hidden = self.issuesMode;
    _issueScroll.hidden = !self.issuesMode;
    _sortBtn.hidden = !self.issuesMode;
    [self fetchIfNeeded];
    [self updateStatus];
}

- (void)controlTextDidChange:(NSNotification *)note {
    if (note.object != _search) return;
    ghrvSetStr(self.viewKeyForFilter, _search.stringValue);
    ghrvSettingsSave();
    if (self.issuesMode) [self regroupIssues];
    else [self rebuildRoots];
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window) [self fetchIfNeeded];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [_issueOutline reloadData];  // chip colors are appearance-dependent
    [self restoreIssueExpansion];
}

- (void)fetchIfNeeded {
    if (!ghrvToken().length) {
        [self showStatus:@"Set your GitHub token: Plugins > GitHub Repo Viewer > Settings (or ⚙)."];
        return;
    }
    if (self.issuesMode) {
        if (!_issuesFetched && !_issuesLoading) [self fetchIssues];
    } else {
        if (!_reposFetched && !_reposLoading) [self fetchRepos];
    }
}

- (void)refresh {
    if (!ghrvToken().length) {
        [self showStatus:@"Set your GitHub token: Plugins > GitHub Repo Viewer > Settings (or ⚙)."];
        return;
    }
    if (self.issuesMode) [self fetchIssues];
    else [self fetchRepos];
}

- (void)refreshClicked:(id)sender { [self refresh]; }
- (void)gearClicked:(id)sender {
    if (self.onOpenSettings) self.onOpenSettings();
}

// ── issue sorting (same "issueSort" key the settings dialog edits) ──────────

static NSArray<NSString *> *sortTitles() {
    return @[@"Recently updated", @"Newest", @"Most commented"];
}
static NSArray<NSString *> *sortKeys() {
    return @[@"updated", @"created", @"comments"];
}

- (void)updateSortTooltip {
    NSString *cur = ghrvGetStr(@"issueSort", @"updated");
    NSUInteger i = [sortKeys() indexOfObject:cur];
    _sortBtn.toolTip = [NSString stringWithFormat:@"Sort issues — %@",
                        sortTitles()[i == NSNotFound ? 0 : i]];
}

- (void)sortClicked:(NSButton *)sender {
    NSMenu *m = [NSMenu new];
    NSString *cur = ghrvGetStr(@"issueSort", @"updated");
    NSArray<NSString *> *titles = sortTitles(), *keys = sortKeys();
    for (NSUInteger i = 0; i < titles.count; i++) {
        NSMenuItem *mi = [m addItemWithTitle:titles[i]
                                      action:@selector(sortPicked:)
                               keyEquivalent:@""];
        mi.target = self;
        mi.representedObject = keys[i];
        mi.state = [cur isEqualToString:keys[i]] ? NSControlStateValueOn
                                                 : NSControlStateValueOff;
    }
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, -2) inView:sender];
}

- (void)sortPicked:(NSMenuItem *)mi {
    NSString *key = mi.representedObject;
    if ([key isEqualToString:ghrvGetStr(@"issueSort", @"updated")]) return;
    ghrvSetStr(@"issueSort", key);
    ghrvSettingsSave();
    [self updateSortTooltip];
    // The sort is also the server-side sort: when the list is truncated it
    // decides WHICH issues we were given, not just their order — refetch.
    if (_issuesFetched && (NSInteger)_allIssues.count < _issueTotal)
        [self fetchIssues];
    else
        [self regroupIssues];
}

- (void)noteViewChanged {
    _tabs.selectedIndex =
        [ghrvGetStr(@"view", @"repos") isEqualToString:@"issues"] ? 1 : 0;
    _search.stringValue = ghrvGetStr(self.viewKeyForFilter, @"");
    [self applyViewChoice];
}

- (void)noteTokenChanged {
    _reposFetched = NO;
    _issuesFetched = NO;
    _allRepos = nil;
    _allIssues = @[];
    [_roots removeAllObjects];
    _groups = @[];
    [_repoOutline reloadData];
    [_issueOutline reloadData];
    [self fetchIfNeeded];
}

- (void)showStatus:(NSString *)status {
    _status.stringValue = status ?: @"";
    _status.toolTip = status;
}

- (void)updateStatus {
    if (self.issuesMode) {
        if (_issuesLoading) return;
        if (!_issuesFetched) { [self showStatus:@""]; return; }
        NSUInteger shown = 0;
        for (GHIssueGroup *g in _groups) shown += g.issues.count;
        NSMutableString *s = [NSMutableString stringWithFormat:
            @"%lu open issue%@ in %lu repositor%@",
            (unsigned long)shown, shown == 1 ? @"" : @"s",
            (unsigned long)_groups.count, _groups.count == 1 ? @"y" : @"ies"];
        if ((NSInteger)_allIssues.count < _issueTotal)
            [s appendFormat:@" · first %lu of %ld", (unsigned long)_allIssues.count,
             (long)_issueTotal];
        if (_issueError.length) [s appendFormat:@" · %@", _issueError];
        [self showStatus:s];
    } else {
        if (_reposLoading) return;
        if (!_reposFetched) { [self showStatus:@""]; return; }
        if (_roots.count == _allRepos.count)
            [self showStatus:[NSString stringWithFormat:@"%lu repositories",
                              (unsigned long)_allRepos.count]];
        else
            [self showStatus:[NSString stringWithFormat:@"%lu of %lu repositories",
                              (unsigned long)_roots.count,
                              (unsigned long)_allRepos.count]];
    }
}

// ── repositories ────────────────────────────────────────────────────────────

- (void)fetchRepos {
    int gen = ++_repoGen;
    _reposLoading = YES;
    [self showStatus:@"Loading repositories…"];
    ghApiFetchRepos(^(NSArray<GHRepo *> *repos, NSString *error) {
        if (gen != self->_repoGen) return;
        self->_reposLoading = NO;
        if (!repos) {
            [self showStatus:[NSString stringWithFormat:@"Could not list repositories — %@",
                              error ?: @"unknown error"]];
            ghrvTrace(@"repos_error %@", error);
            return;
        }
        self->_reposFetched = YES;
        self->_allRepos = repos;
        ghrvTrace(@"repos_loaded %lu%@", (unsigned long)repos.count,
                  error ? [@" partial: " stringByAppendingString:error] : @"");
        [self rebuildRoots];
    });
}

- (void)rebuildRoots {
    NSString *filter = self.issuesMode ? ghrvGetStr(@"filter", @"")
                                       : _search.stringValue;
    filter = [filter stringByTrimmingCharactersInSet:
              NSCharacterSet.whitespaceCharacterSet].lowercaseString;
    [_roots removeAllObjects];
    for (GHRepo *r in _allRepos) {
        if (filter.length &&
            ![r.fullName.lowercaseString containsString:filter]) continue;
        GHNode *n = [GHNode new];
        n.owner = r.owner;
        n.repoName = r.name;
        n.branch = r.defaultBranch;
        n.path = @"";
        n.name = r.fullName;
        n.isDir = YES;
        n.isRepo = YES;
        n.children = [NSMutableArray arrayWithObject:noteNode(@"Loading…")];
        [_roots addObject:n];
    }
    [_repoOutline reloadData];
    NSSet *expanded = [NSSet setWithArray:ghrvGetList(@"expanded")];
    for (GHNode *n in _roots)
        if ([expanded containsObject:n.name]) [_repoOutline expandItem:n];
    [self updateStatus];
}

- (void)loadChildrenOf:(GHNode *)node {
    if (node.loaded || node.loading) return;
    node.loading = YES;
    int gen = _repoGen;
    ghApiFetchDir(node.owner, node.repoName, node.branch, node.path,
                  ^(NSArray<GHEntry *> *entries, NSString *error) {
        if (gen != self->_repoGen) return;
        node.loading = NO;
        if (!entries) {
            node.children = [NSMutableArray arrayWithObject:
                noteNode([NSString stringWithFormat:@"Could not load — %@", error])];
            ghrvTrace(@"dir_error %@/%@ %@: %@", node.owner, node.repoName, node.path, error);
        } else {
            node.loaded = YES;
            NSMutableArray *kids = [NSMutableArray new];
            for (GHEntry *e in entries) {
                GHNode *k = [GHNode new];
                k.owner = node.owner;
                k.repoName = node.repoName;
                k.branch = node.branch;
                k.path = e.path;
                k.name = e.name;
                k.isDir = e.isDir;
                if (k.isDir)
                    k.children = [NSMutableArray arrayWithObject:noteNode(@"Loading…")];
                [kids addObject:k];
            }
            if (!kids.count) [kids addObject:noteNode(@"(empty)")];
            node.children = kids;
            ghrvTrace(@"dir_loaded %@/%@ '%@' %lu entries", node.owner, node.repoName,
                      node.path, (unsigned long)entries.count);
        }
        [self->_repoOutline reloadItem:node reloadChildren:YES];
    });
}

// ── issues ──────────────────────────────────────────────────────────────────

- (void)fetchIssues {
    NSArray<NSString *> *owners = ghrvGetList(@"orgs");
    if (!owners.count) {
        _groups = @[];
        [_issueOutline reloadData];
        [self showStatus:@"No organizations configured — add them in Settings (⚙)."];
        return;
    }
    int gen = ++_issueGen;
    _issuesLoading = YES;
    [self showStatus:[NSString stringWithFormat:@"Loading open issues for %@…",
                      [owners componentsJoinedByString:@", "]]];
    ghApiFetchIssues(owners, ghrvGetStr(@"issueSort", @"updated"),
                     ^(NSArray<GHIssue *> *issues, NSInteger total, NSString *error) {
        if (gen != self->_issueGen) return;
        self->_issuesLoading = NO;
        self->_issuesFetched = YES;
        self->_allIssues = issues ?: @[];
        self->_issueTotal = total;
        self->_issueError = error;
        ghrvTrace(@"issues_loaded %lu of %ld%@", (unsigned long)issues.count, (long)total,
                  error ? [@" errors: " stringByAppendingString:error] : @"");
        [self regroupIssues];
    });
}

- (void)regroupIssues {
    NSString *filter = [(self.issuesMode ? _search.stringValue
                                         : ghrvGetStr(@"issuesFilter", @""))
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
        .lowercaseString;
    NSArray<GHIssue *> *source = _allIssues;
    if (filter.length) {
        NSMutableArray *matched = [NSMutableArray new];
        for (GHIssue *is in source) {
            NSString *hay = [NSString stringWithFormat:@"%@ #%ld %@",
                             is.repoFullName, (long)is.number, is.title].lowercaseString;
            if ([hay containsString:filter]) [matched addObject:is];
        }
        source = matched;
    }
    _groups = ghrvGroupIssues(source, ghrvGetStr(@"issueSort", @"updated"));
    [_issueOutline reloadData];
    [self restoreIssueExpansion];
    [self updateStatus];
}

- (void)restoreIssueExpansion {
    NSSet *collapsed = [NSSet setWithArray:ghrvGetList(@"issuesCollapsed")];
    for (GHIssueGroup *g in _groups) {
        if ([collapsed containsObject:g.repoFullName])
            [_issueOutline collapseItem:g];
        else
            [_issueOutline expandItem:g];
    }
}

// ── outline data source (both outlines) ─────────────────────────────────────

- (NSInteger)outlineView:(NSOutlineView *)ov numberOfChildrenOfItem:(id)item {
    if (ov == _issueOutline) {
        if (!item) return _groups.count;
        if ([item isKindOfClass:GHIssueGroup.class])
            return ((GHIssueGroup *)item).issues.count;
        return 0;
    }
    if (!item) return _roots.count;
    GHNode *n = item;
    return n.isDir ? (NSInteger)n.children.count : 0;
}

- (id)outlineView:(NSOutlineView *)ov child:(NSInteger)index ofItem:(id)item {
    if (ov == _issueOutline) {
        if (!item) return _groups[index];
        return ((GHIssueGroup *)item).issues[index];
    }
    if (!item) return _roots[index];
    return ((GHNode *)item).children[index];
}

- (BOOL)outlineView:(NSOutlineView *)ov isItemExpandable:(id)item {
    if (ov == _issueOutline) return [item isKindOfClass:GHIssueGroup.class];
    return ((GHNode *)item).isDir;
}

- (void)outlineViewItemWillExpand:(NSNotification *)note {
    if (note.object != _repoOutline) return;
    GHNode *n = note.userInfo[@"NSObject"];
    if ([n isKindOfClass:GHNode.class] && n.isDir) [self loadChildrenOf:n];
}

- (void)outlineViewItemDidExpand:(NSNotification *)note {
    [self persistExpansion:note expanded:YES];
}
- (void)outlineViewItemDidCollapse:(NSNotification *)note {
    [self persistExpansion:note expanded:NO];
}
- (void)persistExpansion:(NSNotification *)note expanded:(BOOL)expanded {
    id item = note.userInfo[@"NSObject"];
    if (note.object == _repoOutline && [item isKindOfClass:GHNode.class] &&
        ((GHNode *)item).isRepo) {
        NSMutableOrderedSet *set = [NSMutableOrderedSet
            orderedSetWithArray:ghrvGetList(@"expanded")];
        if (expanded) [set addObject:((GHNode *)item).name];
        else [set removeObject:((GHNode *)item).name];
        ghrvSetList(@"expanded", set.array);
        ghrvSettingsSave();
    } else if (note.object == _issueOutline &&
               [item isKindOfClass:GHIssueGroup.class]) {
        NSMutableOrderedSet *set = [NSMutableOrderedSet
            orderedSetWithArray:ghrvGetList(@"issuesCollapsed")];
        if (expanded) [set removeObject:((GHIssueGroup *)item).repoFullName];
        else [set addObject:((GHIssueGroup *)item).repoFullName];
        ghrvSetList(@"issuesCollapsed", set.array);
        ghrvSettingsSave();
    }
}

// ── outline cells ───────────────────────────────────────────────────────────

- (CGFloat)outlineView:(NSOutlineView *)ov heightOfRowByItem:(id)item {
    if (ov == _issueOutline) return 21;
    return 20;
}

- (NSView *)outlineView:(NSOutlineView *)ov viewForTableColumn:(NSTableColumn *)col
                   item:(id)item {
    if (ov == _issueOutline) {
        if ([item isKindOfClass:GHIssueGroup.class]) {
            GHGroupCellView *v = [ov makeViewWithIdentifier:@"group" owner:self];
            if (!v) {
                v = [GHGroupCellView new];
                v.identifier = @"group";
            }
            [v configure:item];
            return v;
        }
        GHIssueCellView *v = [ov makeViewWithIdentifier:@"issue" owner:self];
        if (!v) {
            v = [GHIssueCellView new];
            v.identifier = @"issue";
        }
        [v configure:item];
        return v;
    }

    GHNode *n = item;
    NSTableCellView *cell = [ov makeViewWithIdentifier:@"node" owner:self];
    if (!cell) {
        cell = [NSTableCellView new];
        cell.identifier = @"node";
        NSImageView *iv = [NSImageView new];
        iv.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:iv];
        cell.imageView = iv;
        NSTextField *tf = [NSTextField labelWithString:@""];
        tf.font = [NSFont systemFontOfSize:11];
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [iv.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor],
            [iv.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [iv.widthAnchor constraintEqualToConstant:14],
            [iv.heightAnchor constraintEqualToConstant:14],
            [tf.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:4],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    if (n.isNote) {
        cell.imageView.image = nil;
        cell.textField.stringValue = n.name ?: @"";
        cell.textField.textColor = NSColor.tertiaryLabelColor;
        cell.textField.font = [NSFont systemFontOfSize:11];
        cell.toolTip = nil;
    } else {
        cell.imageView.image = symbol(n.isRepo ? @"book.closed"
                                                : (n.isDir ? @"folder" : @"doc.text"));
        cell.imageView.contentTintColor =
            n.isRepo ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
        cell.textField.stringValue = n.name ?: @"";
        cell.textField.textColor = NSColor.labelColor;
        cell.textField.font = n.isRepo ? [NSFont systemFontOfSize:11 weight:NSFontWeightMedium]
                                       : [NSFont systemFontOfSize:11];
        cell.toolTip = n.isRepo ? n.name : n.path;
    }
    return cell;
}

// ── actions ─────────────────────────────────────────────────────────────────

- (void)rowDoubleClicked:(id)sender {
    NSOutlineView *ov = sender;
    NSInteger row = ov.clickedRow < 0 ? ov.selectedRow : ov.clickedRow;
    if (row < 0) return;
    id item = [ov itemAtRow:row];
    if (ov == _issueOutline) {
        if ([item isKindOfClass:GHIssue.class]) {
            [self openIssueThread:item];
        } else if ([item isKindOfClass:GHIssueGroup.class]) {
            if ([ov isItemExpanded:item]) [ov collapseItem:item];
            else [ov expandItem:item];
        }
        return;
    }
    GHNode *n = item;
    if (![n isKindOfClass:GHNode.class] || n.isNote) return;
    if (n.isDir) {
        if ([ov isItemExpanded:n]) [ov collapseItem:n];
        else [ov expandItem:n];
        return;
    }
    if (self.onOpenFile) self.onOpenFile(n.owner, n.repoName, n.branch, n.path);
}

- (void)openIssueInBrowser:(GHIssue *)issue {
    if (issue.htmlUrl.length)
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:issue.htmlUrl]];
}

// Fetch the whole thread and open it in the editor as a Markdown snapshot.
// Deliberately NO GHMapping for the cache file: saving the buffer can never
// push anything back to GitHub.
- (void)openIssueThread:(GHIssue *)issue {
    [self showStatus:[NSString stringWithFormat:@"Loading %@ #%ld…",
                      issue.repoFullName, (long)issue.number]];
    ghApiFetchIssueThread(issue.repoFullName, issue.number,
                          ^(GHIssue *detail, NSArray<GHComment *> *comments,
                            NSString *error) {
        if (!detail) {
            [self showStatus:[NSString stringWithFormat:@"Could not load #%ld — %@",
                              (long)issue.number, error ?: @"unknown error"]];
            ghrvTrace(@"thread_error %@ #%ld: %@", issue.repoFullName,
                      (long)issue.number, error);
            return;
        }
        NSString *md = ghrvIssueThreadMarkdown(detail, comments);
        NSString *local = ghrvIssueCachePathFor(detail.repoFullName, detail.number);
        [NSFileManager.defaultManager
                  createDirectoryAtPath:local.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:nil];
        if (![md writeToFile:local atomically:YES
                    encoding:NSUTF8StringEncoding error:nil]) {
            [self showStatus:@"Could not write the issue cache file."];
            return;
        }
        if (self.onOpenLocalFile) self.onOpenLocalFile(local);
        NSString *status = [NSString stringWithFormat:@"%@ #%ld · %lu comment%@",
                            detail.repoFullName, (long)detail.number,
                            (unsigned long)comments.count,
                            comments.count == 1 ? @"" : @"s"];
        if (error.length) status = [status stringByAppendingFormat:@" · %@", error];
        [self showStatus:status];
        ghrvTrace(@"thread_opened %@ #%ld %lu comments%@", detail.repoFullName,
                  (long)detail.number, (unsigned long)comments.count,
                  error.length ? [@" partial: " stringByAppendingString:error] : @"");
    });
}

// ── context menus ───────────────────────────────────────────────────────────

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    NSOutlineView *ov = menu == _repoOutline.menu ? _repoOutline : _issueOutline;
    NSInteger row = ov.clickedRow;
    if (row < 0) return;
    [ov selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
    id item = [ov itemAtRow:row];
    auto add = [&](NSString *title, SEL sel) {
        NSMenuItem *mi = [menu addItemWithTitle:title action:sel keyEquivalent:@""];
        mi.target = self;
        mi.representedObject = item;
    };
    if (ov == _issueOutline) {
        if ([item isKindOfClass:GHIssue.class]) {
            add(@"Open Thread in Editor", @selector(ctxOpenThread:));
            add(@"Open in Browser", @selector(ctxOpenIssue:));
            add(@"Copy URL", @selector(ctxCopyIssueUrl:));
            add(@"Copy Title", @selector(ctxCopyIssueTitle:));
        } else if ([item isKindOfClass:GHIssueGroup.class]) {
            add(@"Open Repository Issues in Browser", @selector(ctxOpenGroup:));
            add(@"Copy Repo Name", @selector(ctxCopyGroupName:));
        }
        return;
    }
    GHNode *n = item;
    if (![n isKindOfClass:GHNode.class] || n.isNote) return;
    if (!n.isDir) add(@"Open", @selector(ctxOpenFile:));
    add(n.isRepo ? @"Copy Repo Name" : @"Copy Path", @selector(ctxCopyPath:));
    add(n.isDir ? @"Copy GitHub URL" : @"Copy Raw URL", @selector(ctxCopyUrl:));
}

- (void)ctxOpenThread:(NSMenuItem *)mi { [self openIssueThread:mi.representedObject]; }
- (void)ctxOpenIssue:(NSMenuItem *)mi { [self openIssueInBrowser:mi.representedObject]; }
- (void)ctxCopyIssueUrl:(NSMenuItem *)mi {
    copyString(((GHIssue *)mi.representedObject).htmlUrl);
}
- (void)ctxCopyIssueTitle:(NSMenuItem *)mi {
    GHIssue *is = mi.representedObject;
    copyString([NSString stringWithFormat:@"%@#%ld %@", is.repoFullName,
                (long)is.number, is.title]);
}
- (void)ctxOpenGroup:(NSMenuItem *)mi {
    GHIssueGroup *g = mi.representedObject;
    NSString *url = [NSString stringWithFormat:@"https://github.com/%@/issues",
                     g.repoFullName];
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}
- (void)ctxCopyGroupName:(NSMenuItem *)mi {
    copyString(((GHIssueGroup *)mi.representedObject).repoFullName);
}
- (void)ctxOpenFile:(NSMenuItem *)mi {
    GHNode *n = mi.representedObject;
    if (self.onOpenFile) self.onOpenFile(n.owner, n.repoName, n.branch, n.path);
}
- (void)ctxCopyPath:(NSMenuItem *)mi {
    GHNode *n = mi.representedObject;
    copyString(n.isRepo ? [NSString stringWithFormat:@"%@/%@", n.owner, n.repoName]
                        : n.path);
}
- (void)ctxCopyUrl:(NSMenuItem *)mi {
    GHNode *n = mi.representedObject;
    NSString *branch = n.branch.length ? n.branch : @"HEAD";
    NSString *url;
    if (n.isRepo || !n.path.length)
        url = [NSString stringWithFormat:@"https://github.com/%@/%@", n.owner, n.repoName];
    else if (n.isDir)
        url = [NSString stringWithFormat:@"https://github.com/%@/%@/tree/%@/%@",
               n.owner, n.repoName, branch, n.path];
    else
        url = [NSString stringWithFormat:@"https://raw.githubusercontent.com/%@/%@/%@/%@",
               n.owner, n.repoName, branch, n.path];
    copyString(url);
}

@end

// ── settings dialog ─────────────────────────────────────────────────────────

@interface GHSettingsController : NSObject
@end
@implementation GHSettingsController
- (void)ok:(id)s     { [NSApp stopModalWithCode:NSModalResponseOK]; }
- (void)cancel:(id)s { [NSApp stopModalWithCode:NSModalResponseCancel]; }
@end

bool ghrvRunSettingsDialog() {
    NSPanel *panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 500, 312)
                  styleMask:NSWindowStyleMaskTitled
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.title = @"GitHub Repo Viewer — Settings";
    NSView *content = panel.contentView;

    auto label = [&](NSString *text, NSRect frame, BOOL small) {
        NSTextField *l = small ? [NSTextField wrappingLabelWithString:text]
                               : [NSTextField labelWithString:text];
        if (small) {
            l.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
            l.textColor = NSColor.secondaryLabelColor;
        }
        l.frame = frame;
        [content addSubview:l];
        return l;
    };

    label(@"GitHub Personal Access Token:", NSMakeRect(12, 282, 460, 16), NO);
    NSSecureTextField *token = [NSSecureTextField new];
    token.frame = NSMakeRect(12, 256, 476, 22);
    token.stringValue = ghrvToken() ?: @"";
    [content addSubview:token];
    label(@"Stored in the macOS Keychain, never in a file. Create one at "
          @"github.com/settings/tokens — classic: “repo” scope; fine-grained: "
          @"Contents read & write (plus Issues read for the Issues view).",
          NSMakeRect(12, 208, 476, 44), YES);

    label(@"Issues view — organizations or users (comma-separated):",
          NSMakeRect(12, 184, 476, 16), NO);
    NSTextField *orgs = [NSTextField new];
    orgs.frame = NSMakeRect(12, 158, 476, 22);
    orgs.stringValue = [ghrvGetList(@"orgs") componentsJoinedByString:@", "];
    orgs.placeholderString = @"e.g. nextpad-plus-plus, nextpad-plus-plus-plugins";
    [content addSubview:orgs];

    label(@"Sort issues by:", NSMakeRect(12, 124, 110, 16), NO);
    NSPopUpButton *sort = [[NSPopUpButton alloc]
        initWithFrame:NSMakeRect(118, 117, 190, 26) pullsDown:NO];
    [sort addItemsWithTitles:@[@"Recently updated", @"Newest", @"Most commented"]];
    NSString *cur = ghrvGetStr(@"issueSort", @"updated");
    [sort selectItemAtIndex:[cur isEqualToString:@"created"] ? 1
                            : ([cur isEqualToString:@"comments"] ? 2 : 0)];
    [content addSubview:sort];

    NSButton *confirm = [NSButton checkboxWithTitle:
        @"Ask before pushing a save to GitHub" target:nil action:nil];
    confirm.frame = NSMakeRect(12, 84, 476, 18);
    confirm.state = ghrvGetBool(@"confirmPush", YES) ? NSControlStateValueOn
                                                     : NSControlStateValueOff;
    [content addSubview:confirm];
    label(@"Saving a file opened from the panel commits it to the repository's "
          @"default branch.", NSMakeRect(12, 48, 476, 30), YES);

    GHSettingsController *c = [GHSettingsController new];
    auto button = [&](NSString *title, NSRect frame, SEL action) {
        NSButton *b = [NSButton buttonWithTitle:title target:c action:action];
        b.frame = frame;
        b.bezelStyle = NSBezelStyleRounded;
        [content addSubview:b];
        return b;
    };
    NSButton *cancel = button(@"Cancel", NSMakeRect(298, 10, 92, 28), @selector(cancel:));
    NSButton *ok     = button(@"Save", NSMakeRect(396, 10, 92, 28), @selector(ok:));
    ok.keyEquivalent = @"\r";
    cancel.keyEquivalent = @"\033";

    [panel center];
    NSModalResponse r = [NSApp runModalForWindow:panel];
    [panel orderOut:nil];
    if (r != NSModalResponseOK) return false;

    ghrvSetToken([token.stringValue stringByTrimmingCharactersInSet:
                  NSCharacterSet.whitespaceAndNewlineCharacterSet]);
    NSMutableOrderedSet<NSString *> *owners = [NSMutableOrderedSet new];
    for (NSString *part in [orgs.stringValue
             componentsSeparatedByCharactersInSet:
                 [NSCharacterSet characterSetWithCharactersInString:@", \n"]])
        if (part.length) [owners addObject:part];
    ghrvSetList(@"orgs", owners.array);
    NSArray *sortKeys = @[@"updated", @"created", @"comments"];
    ghrvSetStr(@"issueSort", sortKeys[sort.indexOfSelectedItem]);
    ghrvSetBool(@"confirmPush", confirm.state == NSControlStateValueOn);
    ghrvSettingsSave();
    return true;
}
