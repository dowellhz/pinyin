#import "HomeViewController.h"
#import "QPSharedConfig.h"

typedef NS_ENUM(NSInteger, QPSection) {
    QPSectionGuide = 0,
    QPSectionSandbox,
    QPSectionSmart,
    QPSectionPrivacy,
    QPSectionCount
};

@interface HomeViewController () <UITextFieldDelegate>
@end

@implementation HomeViewController {
    UITextField *_trialField;
    BOOL _keyboardEnabled;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"轻拼";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshKeyboardStatus)
                                               name:UIApplicationWillEnterForegroundNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshKeyboardStatus)
                                               name:UITextInputCurrentInputModeDidChangeNotification
                                             object:nil];
    [self refreshKeyboardStatus];
    [self buildHeader];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--auto-focus-trial"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self->_trialField becomeFirstResponder];
        });
    }
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (BOOL)detectKeyboardEnabled {
    NSString *prefix = [NSBundle.mainBundle.bundleIdentifier ?: @"local.inputmethod.QingPin" stringByAppendingString:@"."];
    NSArray *keyboards = [NSUserDefaults.standardUserDefaults arrayForKey:@"AppleKeyboards"];
    for (id item in keyboards) {
        if ([item isKindOfClass:NSString.class] && [(NSString *)item hasPrefix:prefix]) {
            return YES;
        }
    }
    for (UITextInputMode *mode in UITextInputMode.activeInputModes) {
        @try {
            id ident = [mode valueForKey:@"identifier"];
            if ([ident isKindOfClass:NSString.class] && [(NSString *)ident hasPrefix:prefix]) {
                return YES;
            }
        } @catch (NSException *e) { (void)e; }
    }
    return NO;
}

- (void)refreshKeyboardStatus {
    _keyboardEnabled = [self detectKeyboardEnabled];
    [self buildHeader];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:QPSectionGuide]
                  withRowAnimation:UITableViewRowAnimationNone];
}

- (void)buildHeader {
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, CGRectGetWidth(self.view.bounds), 108)];
    UIColor *jade = [UIColor colorWithRed:0.078 green:0.404 blue:0.263 alpha:1.0];

    UIView *badge = [[UIView alloc] initWithFrame:CGRectMake(20, 16, 56, 56)];
    badge.backgroundColor = jade;
    badge.layer.cornerRadius = 13.0;
    badge.layer.cornerCurve = kCACornerCurveContinuous;

    UILabel *glyph = [[UILabel alloc] initWithFrame:badge.bounds];
    glyph.text = @"轻";
    glyph.textColor = UIColor.whiteColor;
    glyph.font = [UIFont systemFontOfSize:28.0 weight:UIFontWeightSemibold];
    glyph.textAlignment = NSTextAlignmentCenter;
    [badge addSubview:glyph];
    [header addSubview:badge];

    UILabel *subtitle = [[UILabel alloc] initWithFrame:CGRectMake(88, 18, 280, 22)];
    subtitle.text = @"离线 8M 语言模型简体拼音键盘";
    subtitle.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
    subtitle.textColor = UIColor.labelColor;
    [header addSubview:subtitle];

    UILabel *status = [[UILabel alloc] initWithFrame:CGRectMake(88, 44, 280, 24)];
    status.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    if (_keyboardEnabled) {
        status.text = @"● 已添加到系统键盘";
        status.textColor = UIColor.systemGreenColor;
    } else {
        status.text = @"○ 尚未添加到系统键盘";
        status.textColor = UIColor.systemOrangeColor;
    }
    [header addSubview:status];

    self.tableView.tableHeaderView = header;
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return QPSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case QPSectionGuide: return 4;
        case QPSectionSandbox: return 1;
        case QPSectionSmart: return 5;
        case QPSectionPrivacy: return 2;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case QPSectionGuide: return @"启用轻拼键盘";
        case QPSectionSandbox: return @"现场打字试用";
        case QPSectionSmart: return @"输入与智能排序";
        case QPSectionPrivacy: return @"本机词频与隐私";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    if (section == QPSectionGuide) {
        return @"无需开启「允许完全访问」即可 100% 离线使用 8M 语言模型智能整句、简混拼与错拼纠错。";
    }
    if (section == QPSectionPrivacy) {
        return @"轻拼 1.2.2 · 所有拼音解码与语言模型推理均在设备本地离线完成，不请求任何网络权限。";
    }
    return nil;
}

- (UITableViewCell *)switchCellWithTitle:(NSString *)title
                                  symbol:(NSString *)symbol
                                      on:(BOOL)on
                                     tag:(NSInteger)tag {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
    cfg.text = title;
    cfg.image = [UIImage systemImageNamed:symbol];
    cfg.imageProperties.tintColor = [UIColor colorWithRed:0.078 green:0.404 blue:0.263 alpha:1.0];
    cell.contentConfiguration = cfg;
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.tag = tag;
    [sw addTarget:self action:@selector(onSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    if (indexPath.section == QPSectionGuide) {
        if (indexPath.row < 3) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            NSArray<NSString *> *steps = @[
                @"1. 打开「设置 → 通用 → 键盘 → 键盘」",
                @"2. 点击「添加新键盘…」，选择「轻拼」",
                @"3. 在输入框按左下角 🌐 切换到「轻拼」"
            ];
            NSArray<NSString *> *icons = @[@"gear", @"plus.circle", @"globe"];
            UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
            cfg.text = steps[(NSUInteger)indexPath.row];
            cfg.textProperties.font = [UIFont systemFontOfSize:15.0];
            cfg.image = [UIImage systemImageNamed:icons[(NSUInteger)indexPath.row]];
            cfg.imageProperties.tintColor = UIColor.secondaryLabelColor;
            cell.contentConfiguration = cfg;
            return cell;
        }
        UITableViewCell *btnCell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        UIListContentConfiguration *cfg = [btnCell defaultContentConfiguration];
        cfg.text = @"打开系统设置";
        cfg.textProperties.color = UIColor.systemBlueColor;
        cfg.textProperties.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
        btnCell.contentConfiguration = cfg;
        btnCell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return btnCell;
    }

    if (indexPath.section == QPSectionSandbox) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        if (!_trialField) {
            _trialField = [[UITextField alloc] initWithFrame:CGRectZero];
            _trialField.accessibilityIdentifier = @"TrialInputField";
            _trialField.placeholder = @"点此试输 nhsj / qbwjcyx / woxiangchifna…";
            _trialField.font = [UIFont systemFontOfSize:16.0];
            _trialField.clearButtonMode = UITextFieldViewModeWhileEditing;
            _trialField.returnKeyType = UIReturnKeyDone;
            _trialField.delegate = self;
            _trialField.translatesAutoresizingMaskIntoConstraints = NO;
        }
        [cell.contentView addSubview:_trialField];
        [NSLayoutConstraint activateConstraints:@[
            [_trialField.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
            [_trialField.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0],
            [_trialField.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12.0],
            [_trialField.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-12.0],
            [_trialField.heightAnchor constraintGreaterThanOrEqualToConstant:28.0]
        ]];
        return cell;
    }

    if (indexPath.section == QPSectionSmart) {
        switch (indexPath.row) {
            case 0: return [self switchCellWithTitle:@"智能选词（离线 8M 模型）"
                                              symbol:@"sparkles"
                                                  on:QPSharedConfig.smartRankingEnabled tag:100];
            case 1: return [self switchCellWithTitle:@"拼音纠错（错拼与易混音）"
                                              symbol:@"checkmark.bubble"
                                                  on:QPSharedConfig.correctionsEnabled tag:101];
            case 2: return [self switchCellWithTitle:@"下一词联想"
                                              symbol:@"text.append"
                                                  on:QPSharedConfig.predictionsEnabled tag:102];
            case 3: return [self switchCellWithTitle:@"双击空格输入句号"
                                              symbol:@"period"
                                                  on:QPSharedConfig.doubleSpacePeriodEnabled tag:103];
            default: return [self switchCellWithTitle:@"按键触感震动"
                                               symbol:@"hand.tap"
                                                   on:QPSharedConfig.hapticsEnabled tag:104];
        }
    }

    if (indexPath.row == 0) {
        return [self switchCellWithTitle:@"暂停本机词频学习"
                                  symbol:@"pause.circle"
                                      on:QPSharedConfig.learningPaused tag:200];
    }
    UITableViewCell *clearCell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *cfg = [clearCell defaultContentConfiguration];
    cfg.text = @"清空个人学习词库";
    cfg.textProperties.color = UIColor.systemRedColor;
    clearCell.contentConfiguration = cfg;
    return clearCell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == QPSectionGuide && indexPath.row == 3) {
        NSURL *url = [NSURL URLWithString:UIApplicationOpenSettingsURLString];
        if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    } else if (indexPath.section == QPSectionPrivacy && indexPath.row == 1) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"清空个人学习词库？"
            message:@"将清除本机记录的全部常用词频与置顶偏好，此操作不可撤销。"
            preferredStyle:UIAlertControllerStyleActionSheet];
        [alert addAction:[UIAlertAction actionWithTitle:@"确认清空" style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction *action) {
                (void)action;
                LearnedWords *store = [QPSharedConfig openLearnedStore];
                [store erase];
            }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        alert.popoverPresentationController.sourceView = [tableView cellForRowAtIndexPath:indexPath];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

- (void)onSwitchChanged:(UISwitch *)sender {
    switch (sender.tag) {
        case 100: QPSharedConfig.smartRankingEnabled = sender.isOn; break;
        case 101: QPSharedConfig.correctionsEnabled = sender.isOn; break;
        case 102: QPSharedConfig.predictionsEnabled = sender.isOn; break;
        case 103: QPSharedConfig.doubleSpacePeriodEnabled = sender.isOn; break;
        case 104: QPSharedConfig.hapticsEnabled = sender.isOn; break;
        case 200: QPSharedConfig.learningPaused = sender.isOn; break;
        default: break;
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

@end
