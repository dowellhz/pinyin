static void checkServerRouting(Engine *engine) {
    // A web editor may expose only the selection, even during live preedit.
    for (int action = 0; action < 7; ++action) {
        Document *a = [Document new], *b = [Document new];
        a.text = @"A:";
        b.text = @"B";
        a.omitMarkedRange = b.omitMarkedRange = YES;
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = a;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        for (NSString *key in @[@"d",@"a",@"n",@"d",@"u"]) {
            a.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0,key,0,1) client:client]);
        }
        a.turnMutations = 0;
        void (^click)(NSInteger) = ctl.candidateClickHandler;
        assert(click);
        if (action == 0 || action == 5) {
            if (action == 5) {
                a.useOverrideSelectedRange = YES;
                a.overrideSelectedRange = NSMakeRange(NSNotFound,0);
                // An unavailable caret must not leak Space to the editor.
                assert([ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,2) client:client]);
                assert(ctl.candidatesVisible && a.insertCalls == 0 && [a.marked isEqual:@"dandu"]);
                a.useOverrideSelectedRange = NO;
                assert([ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,3) client:client]);
            }
            click(0);
            assert([a.text isEqual:@"A:单独"]);
        } else {
            client.target = b;
            if (action == 1) click(0);
            if (action == 2) assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,2) client:client]);
            if (action == 3) {
                assert([ctl handleEvent:keyDownEvent(0,@"n",0,2) client:client]);
                assert([b.marked isEqual:@"n"]);
            }
            if (action == 4) {
                b.omitMarkedRange = NO;
                b.marked = @"other";
                click(0);
                assert([b.marked isEqual:@"other"]);
            }
            if (action == 6) {
                b.useOverrideSelectedRange = YES;
                b.overrideSelectedRange = NSMakeRange(a.text.length + a.marked.length,2);
                click(0);
            }
            assert(b.insertCalls == 0 && b.setMarkedCalls == (action == 3 ? 1u : 0u));
        }
        [ctl inputControllerWillClose];
    }
    for (int action = 0; action < 9; ++action) {
        Document *old = [Document new], *current = [Document new];
        old.text = @"A:";
        current.text = @"B:";
        _IPMDServerClientWrapperTestMock *a = [_IPMDServerClientWrapperTestMock new];
        _IPMDServerClientWrapperTestMock *b = [_IPMDServerClientWrapperTestMock new];
        a.target = old;
        b.target = current;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)a];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:a];
        [ctl deactivateServer:a];
        [ctl activateServer:b];
        for (NSString *c in @[@"d",@"a",@"n",@"d",@"u"]) {
            current.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0,c,0,1) client:b]);
        }
        void (^choose)(NSInteger) = ctl.candidateClickHandler;
        assert(choose);
        current.turnMutations = 0;
        if (action < 3) {
            NSEvent *late = action == 0 ? flagsEvent(kVK_Shift,NSEventModifierFlagShift,2) :
                keyDownEvent(0,action == 1 ? @"n" : @" ",0,2);
            assert(![ctl handleEvent:late client:a]);
            assert(ctl.candidatesVisible && [ctl.session.raw isEqual:@"dandu"]);
            choose(0);
            assert([current.text isEqual:@"B:单独"] && !current.marked.length);
        } else {
            // The same IMK object can serve a different editor without an activation.
            b.target = old;
            if (action == 3) old.marked = @"other";
            if (action == 4) [ctl commitComposition:b];
            else if (action == 5) [ctl deactivateServer:b];
            else if (action == 6) choose(0);
            else if (action == 7) {
                assert([ctl handleEvent:keyDownEvent(0,@"n",0,2) client:b]);
                assert([old.marked isEqual:@"n"] && [ctl.session.raw isEqual:@"n"]);
            } else [ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,2) client:b];
            if (action == 3) assert([old.marked isEqual:@"other"]);
        }
        assert(old.insertCalls == 0 && old.setMarkedCalls == (action == 7 ? 1u : 0u));
        [ctl inputControllerWillClose];
    }
}

static void checkWebMarkReadback(Engine *engine) {
    for (int scenario = 0; scenario < 7; ++scenario) {
        Document *doc = [Document new];
        doc.text = @"";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        assert([ctl handleEvent:keyDownEvent(0,@"a",0,1) client:client]);
        doc.turnMutations = 0;
        if (scenario == 0) doc.truncatedSubstringCount = 1;
        if (scenario == 1) doc.nilAttributedSubstringCount = 1;
        assert([ctl handleEvent:keyDownEvent(0,@"n",0,2) client:client]);
        assert(ctl.candidatesVisible && [doc.marked isEqual:@"an"]);
        doc.turnMutations = 0;
        if (scenario == 2) doc.truncatedSubstringCount = 1;
        if (scenario == 3) doc.nilAttributedSubstringCount = 1;
        if (scenario == 4) doc.truncatedSubstringCount = 2;
        if (scenario >= 5) {
            Document *other = [Document new];
            other.text = @"";
            other.marked = scenario == 5 ? @"shi" : @"ni";
            doc.truncatedSubstringCount = 1;
            doc.onAttributedSubstringQuery = ^{ client.target = other; };
            assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,3) client:client]);
            assert(!doc.turnMutations && !other.turnMutations);
            assert(other.attributedSubstringCalls == (scenario == 5 ? 0u : 1u));
        } else {
            assert([ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,4) client:client]);
            assert([doc.text isEqual:@"安"] && doc.insertCalls == 1 && !doc.marked.length);
        }
        [ctl inputControllerWillClose];
    }
}

static void checkStaleMarkReadback(Engine *engine) {
    for (int scenario = 0; scenario < 13; ++scenario) {
        Document *doc = [Document new];
        doc.text = @"前文";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        doc.staleSubstring = scenario < 8 || scenario >= 10;
        if (scenario >= 10) {
            doc.useOverrideSelectedRange = YES;
            doc.overrideSelectedRange = NSMakeRange(scenario == 10 ? 0 : 120, 0);
        }
        for (NSString *key in @[@"a", @"n"]) {
            if (scenario == 8 && [key isEqual:@"n"]) {
                __weak Document *weakDoc = doc;
                doc.onSetMarkedText = ^{ weakDoc.staleSubstring = YES; };
            }
            doc.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0,key,0,1) client:client]);
        }
        assert(ctl.candidatesVisible && [doc.marked isEqual:@"an"]);
        doc.turnMutations = 0;
        if (scenario == 12) doc.overrideSelectedRange = NSMakeRange(2,2);
        if (scenario == 9) {
            doc.staleSubstring = YES;
            assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,1.5) client:client]);
            assert([ctl.session.raw isEqual:@"an"] && !doc.turnMutations);
            doc.staleSubstring = NO;
        }
        if (scenario < 3 || scenario >= 8) {
            if (scenario == 2) {
                ++ctl.simulatedMouseDownCount;
                ctl.candidateClickHandler(0);
            } else {
                BOOL digit = scenario == 1;
                assert([ctl handleEvent:keyDownEvent(digit ? kVK_ANSI_1 : kVK_Space,
                    digit ? @"1" : @" ",0,2) client:client]);
            }
            assert([doc.text isEqual:@"前文安"] && doc.insertCalls == 1);
            if (scenario >= 10) {
                doc.overrideSelectedRange = NSMakeRange(120,0);
                for (NSString *key in @[@"n", @"i", @"h", @"a", @"o", @" "]) {
                    doc.turnMutations = 0;
                    assert([ctl handleEvent:keyDownEvent([key isEqual:@" "] ? kVK_Space : 0,key,0,3) client:client]);
                }
                assert([doc.text isEqual:@"前文安你好"] && doc.insertCalls == 2);
            }
        } else {
            Document *other = [Document new];
            other.text = @"后文";
            other.marked = @"ni";
            if (scenario == 3) ++ctl.simulatedMouseDownCount;
            if (scenario == 4) other.text = @"";
            if (scenario == 5) {
                other.useOverrideSelectedRange = YES;
                other.overrideSelectedRange = NSMakeRange(3,0);
            }
            if (scenario == 6) {
                other.marked = @"shi";
                doc.onSelectedRangeQuery = ^{ client.target = other; };
            } else {
                client.target = other;
            }
            if (scenario == 7) [ctl commitComposition:client];
            else assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",0,2) client:client]);
            assert(!doc.turnMutations && !other.turnMutations);
        }
        [ctl inputControllerWillClose];
    }
}

static void checkIndependentWebSelection(Engine *engine) {
    // A document selection or an autocomplete suffix can outlive the first key.
    // The host's marked span still follows every edit, but its text cache lags.
    typedef NS_ENUM(int, Selection) { QuoteBefore, QuoteAfter, Completion, OnlyAtCommit };
    for (Selection selection = QuoteBefore; selection <= OnlyAtCommit; ++selection) {
        for (int choice = 0; choice < 3; ++choice) {
            Document *doc = [Document new];
            doc.text = @"前文";
            doc.staleSubstring = YES;
            _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
            client.target = doc;
            QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
                ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
            [ctl setSimulatesServerClientTracking:YES];
            [ctl activateServer:client];
            NSTimeInterval time = 1;
            for (NSString *raw in @[@"an", @"nihao"]) {
                for (NSUInteger i = 0; i <= raw.length; ++i) {
                    BOOL commit = i == raw.length;
                    doc.useOverrideSelectedRange = selection != OnlyAtCommit || commit;
                    doc.overrideSelectedRange = selection == QuoteBefore ? NSMakeRange(0, 2) :
                        selection == Completion ? NSMakeRange(doc.text.length + doc.marked.length, 7) :
                        NSMakeRange(100, 20);
                    doc.turnMutations = 0;
                    if (!commit) {
                        NSString *key = [raw substringWithRange:NSMakeRange(i, 1)];
                        assert([ctl handleEvent:keyDownEvent(0, key, 0, time) client:client]);
                        assert(ctl.candidatesVisible && [ctl.session.raw isEqual:[raw substringToIndex:i + 1]]);
                    } else if (choice == 2) {
                        ++ctl.simulatedMouseDownCount;
                        ctl.candidateClickHandler(0);
                    } else {
                        assert([ctl handleEvent:keyDownEvent(choice ? kVK_ANSI_1 : kVK_Space,
                            choice ? @"1" : @" ", 0, time) client:client]);
                    }
                    time += 0.1;
                    assert(doc.turnMutations == 1);
                }
                assert(!doc.marked.length && !ctl.session.raw.length);
            }
            assert([doc.text isEqual:@"前文安你好"] && doc.insertCalls == 2);
            [ctl inputControllerWillClose];
        }
    }
}

static void checkWebSelectionGuards(Engine *engine) {
    typedef NS_ENUM(int, Guard) { PartialOverlap, InvalidRange, ChangedMark, ClickDuringRead };
    for (Guard guard = PartialOverlap; guard <= ClickDuringRead; ++guard) {
        Document *doc = [Document new];
        doc.text = @"前文";
        doc.staleSubstring = YES;
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        assert([ctl handleEvent:keyDownEvent(0, @"a", 0, 1) client:client]);
        doc.turnMutations = 0;
        assert([ctl handleEvent:keyDownEvent(0, @"n", 0, 2) client:client]);
        doc.turnMutations = 0;
        doc.useOverrideSelectedRange = YES;
        doc.overrideSelectedRange = NSMakeRange(4, 7);
        Document *other = [Document new];
        other.text = doc.text;
        other.marked = guard == ChangedMark ? @"shi" : @"ni";
        if (guard == PartialOverlap) doc.overrideSelectedRange = NSMakeRange(3, 2);
        else if (guard == InvalidRange) doc.overrideSelectedRange = NSMakeRange(NSNotFound - 1, 3);
        else doc.onSelectedRangeQuery = ^{
            if (guard == ClickDuringRead) ++ctl.simulatedMouseDownCount;
            client.target = other;
        };
        assert(![ctl handleEvent:keyDownEvent(kVK_Space, @" ", 0, 3) client:client]);
        assert(!doc.turnMutations && !other.turnMutations);
        if (client.target == doc) {
            doc.overrideSelectedRange = NSMakeRange(4, 7);
            assert([ctl handleEvent:keyDownEvent(kVK_Space, @" ", 0, 4) client:client]);
            assert([doc.text isEqual:@"前文安"] && doc.insertCalls == 1);
        }
        [ctl inputControllerWillClose];
    }
}

static BOOL sendServerKey(QingInputController *ctl, _IPMDServerClientWrapperTestMock *client, NSString *key) {
    client.target.turnMutations = 0;
    NSUInteger code = [key isEqual:@" "] ? kVK_Space : [key isEqual:@"1"] ? kVK_ANSI_1 : 0;
    if ([key isEqual:@"\r"]) code = kVK_Return;
    return [ctl handleEvent:keyDownEvent(code,key,0,gSimEventClock += 0.03) client:client];
}

static QingInputController *serverController(Engine *engine, _IPMDServerClientWrapperTestMock *client,
                                             InputModes *modes) {
    QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
        ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:modes client:(id)client];
    [ctl setSimulatesServerClientTracking:YES];
    [ctl activateServer:client];
    return ctl;
}

static void checkContinuousWebInput(Engine *engine) {
    enum { Empty, MissingAtCommit, Prefix, NoTextAndClick, CaretSwitch, TextSwitch, DifferentMark };
    for (int test = Empty; test <= DifferentMark; ++test) {
        Document *doc = [Document new], *other = [Document new];
        doc.text = other.text = @"";
        other.marked = @"ni";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = serverController(engine,client,nil);
        if (test == Empty) doc.nilAttributedSubstringCount = 500;
        assert(sendServerKey(ctl, client, @"a"));
        assert(sendServerKey(ctl, client, @"n"));
        assert([doc.marked isEqual:@"an"] && ctl.candidatesVisible);
        if (test == Prefix) doc.truncatedSubstringCount = 500;
        else doc.nilAttributedSubstringCount = 500;
        if (test == NoTextAndClick) ++ctl.simulatedMouseDownCount;
        if (test == CaretSwitch) doc.onSelectedRangeQuery = ^{ client.target = other; };
        if (test == TextSwitch) doc.onAttributedSubstringQuery = ^{ client.target = other; };
        if (test == DifferentMark) client.target = other;
        if (test >= NoTextAndClick) {
            assert(!sendServerKey(ctl,client,@" "));
            assert(!doc.insertCalls && !other.turnMutations && [other.marked isEqual:@"ni"]);
        } else {
            NSUInteger reads = doc.attributedSubstringCalls;
            assert(sendServerKey(ctl,client,@" "));
            if (test == Empty) assert(doc.attributedSubstringCalls == reads + 1);
            assert([doc.text isEqual:@"安"] && doc.insertCalls == 1);
            for (NSString *key in @[@"n",@"i",@"h",@"a",@"o",@" "]) assert(sendServerKey(ctl,client,key));
            assert([doc.text isEqual:@"安你好"] && doc.insertCalls == 2 && !doc.marked.length);
        }
        [ctl inputControllerWillClose];
    }
}

// Keep the host behind for the entire event. A test which catches up in
// selectedRange only exercises the synchronous recovery path.
static void checkDelayedWebInput(Engine *engine) {
    enum { OneEmpty, Two, TwoEmpty, Three, LateEmpty, MovedEmpty, LeftTwo, RightTwo, Ongoing };
    for (int mode = OneEmpty; mode <= Ongoing; ++mode) {
        for (NSString *key in @[@" ",@"1",@"\r"]) {
            Document *doc = [Document new];
            doc.text = mode == LeftTwo ? @"前😀" : @"前";
            _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
            client.target = doc;
            QingInputController *ctl = serverController(engine,client,nil);
            doc.omitMarkedRange = mode == LateEmpty;
            if (mode != Two && mode != Three) doc.nilAttributedSubstringCount = 100;
            assert(sendServerKey(ctl,client,@"a"));
            doc.omitMarkedRange = NO;
            assert(sendServerKey(ctl,client,@"n"));
            assert(ctl.session.markedClientRangeSupported);
            if (mode == Ongoing) doc.marked = @"a";
            assert(sendServerKey(ctl,client,@"g"));
            if (mode == Three) assert(sendServerKey(ctl,client,@"e"));
            if (mode == OneEmpty) doc.marked = @"an";
            if (mode == Two || mode == TwoEmpty || mode == Three || mode == Ongoing) doc.marked = @"a";
            if (mode == MovedEmpty) doc.text = @"";
            // A surrogate pair moves the mark by exactly two UTF-16 units.
            if (mode == LeftTwo) doc.text = @"前";
            if (mode == RightTwo) doc.text = @"前😀";
            assert(ctl.candidatesVisible);
            NSString *before = doc.text;
            NSString *expected = [key isEqual:@"\r"] ? ctl.session.raw : ctl.session.items.firstObject.text;
            assert(expected.length);
            NSUInteger reads = doc.attributedSubstringCalls;
            assert(sendServerKey(ctl,client,key));
            // A known lag should not trigger repeated synchronous text reads.
            assert(doc.attributedSubstringCalls == reads + 1);
            assert(doc.insertCalls == 1 && !doc.marked.length && !ctl.candidatesVisible);
            assert([doc.text isEqual:[before stringByAppendingString:expected]]);
            for (NSString *letter in @[@"n",@"i",@"h",@"a",@"o",@" "])
                assert(sendServerKey(ctl,client,letter));
            assert(doc.insertCalls == 2 && [doc.text hasSuffix:@"你好"]);
            [ctl inputControllerWillClose];
        }
    }
}

// Keep the old range visible through the post-write probe, or let the
// client report the new range before its cache falls back to the old one.
static void editWebMark(QingInputController *ctl, _IPMDServerClientWrapperTestMock *client,
                        NSString *raw, NSString *pick, BOOL delayed) {
    Document *doc = client.target;
    for (NSUInteger i = 0; i < raw.length; ++i)
        assert(sendServerKey(ctl,client,[raw substringWithRange:NSMakeRange(i,1)]));
    NSString *old = doc.marked;
    if (delayed) {
        __weak Document *target = doc;
        doc.onSetMarkedText = ^{ target.marked = old; };
    }
    doc.turnMutations = 0;
    if (!pick.length) {
        assert([ctl handleEvent:keyDownEvent(kVK_Delete,@"",0,gSimEventClock += 0.03) client:client]);
    } else {
        NSUInteger index = [[ctl.session.items valueForKey:@"text"] indexOfObject:pick];
        assert(index < (NSUInteger)ctl.session.candidateCount && ctl.candidateClickHandler);
        ctl.candidateClickHandler((NSInteger)index);
    }
    assert(ctl.candidatesVisible && doc.turnMutations == 1 && !doc.insertCalls);
    assert(![old isEqual:ctl.session.markedClientText] && ctl.session.markedClientText.length);
}

static void checkEditedWebInput(Engine *engine) {
    enum { OldText, EmptyThroughout, CurrentCaret, OldTextAfterUpdate, EmptyAfterUpdate };
    for (NSArray *edit in @[@[@"ang",@""], @[@"shurufa",@"输入"], @[@"anihao",@"啊"],
                             @[@"zhonghuarenmingongheguofa",@"中华人民共和国"]]) {
        for (int mode = OldText; mode <= EmptyAfterUpdate; ++mode) {
            for (NSString *key in @[@" ",@"1",@"\r",@"g"]) {
                Document *doc = [Document new];
                doc.text = @"前";
                _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
                client.target = doc;
                QingInputController *ctl = serverController(engine,client,nil);
                editWebMark(ctl,client,edit[0],edit[1],mode == OldText || mode == EmptyThroughout);
                NSString *current = ctl.session.markedClientText;
                if (mode == CurrentCaret) {
                    doc.useOverrideSelectedRange = YES;
                    doc.overrideSelectedRange = NSMakeRange(doc.text.length + current.length,0);
                }
                if (mode == EmptyAfterUpdate) assert([doc.marked isEqual:current]);
                if (mode == EmptyThroughout || mode == CurrentCaret || mode == EmptyAfterUpdate)
                    doc.nilAttributedSubstringCount = 10;
                doc.marked = edit[0];
                NSString *suffix = [key isEqual:@"\r"] ? ctl.session.raw : ctl.session.items.firstObject.text;
                NSString *expected = [edit[1] stringByAppendingString:suffix];
                NSUInteger reads = doc.attributedSubstringCalls;
                assert(sendServerKey(ctl,client,key) && doc.turnMutations == 1);
                if (current.length < [edit[0] length] && ![key isEqual:@"g"])
                    assert(doc.attributedSubstringCalls == reads + 1);
                if ([key isEqual:@"g"]) {
                    assert(!doc.insertCalls && ctl.candidatesVisible && [ctl.session.raw hasSuffix:@"g"]);
                    assert([doc.marked isEqual:ctl.session.markedClientText]);
                } else {
                    assert(doc.insertCalls == 1 && !doc.marked.length && !ctl.candidatesVisible);
                    assert([doc.text isEqual:[@"前" stringByAppendingString:expected]]);
                }
                if (mode == EmptyAfterUpdate) {
                    doc.nilAttributedSubstringCount = 0;
                    if ([key isEqual:@"g"]) assert(sendServerKey(ctl,client,@" "));
                    for (NSString *letter in @[@"n",@"i",@"h",@"a",@"o",@" "])
                        assert(sendServerKey(ctl,client,letter));
                    assert(doc.insertCalls == 2 && [doc.text hasSuffix:@"你好"]);
                }
                [ctl inputControllerWillClose];
            }
        }
    }
}

static void checkEditedWebGuards(Engine *engine) {
    enum { Foreign, Intermediate, OldStale, ReadFailed, Outside, Shifted, Click, ClickDuringRead, SecureDuringRead };
    for (int mode = Foreign; mode <= SecureDuringRead; ++mode) {
        Document *doc = [Document new], *other = [Document new];
        doc.text = other.text = @"前";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = serverController(engine,client,nil);
        doc.staleSubstring = mode == OldStale;
        editWebMark(ctl,client,@"shurufa",@"输入",NO);
        other.marked = mode == Intermediate ? @"short" : @"xxxxxxx";
        if (mode == Intermediate || mode >= Outside) other.nilAttributedSubstringCount = 10;
        if (mode == ReadFailed) other.throwAttributedSubstringCount = 10;
        if (mode == Outside) {
            other.useOverrideSelectedRange = YES;
            other.overrideSelectedRange = NSMakeRange(0,0);
        }
        if (mode == Shifted) {
            other.text = @"前文";
            other.marked = @"shurufa";
            other.nilAttributedSubstringCount = 0;
        }
        if (mode == Click) ++ctl.simulatedMouseDownCount;
        if (mode == ClickDuringRead) other.onSelectedRangeQuery = ^{ ++ctl.simulatedMouseDownCount; };
        if (mode == SecureDuringRead) other.onSelectedRangeQuery = ^{ simulatedSecureInput = YES; };
        client.target = other;
        BOOL handled = sendServerKey(ctl,client,@" ");
        assert(!other.insertCalls);
        if (mode == SecureDuringRead) {
            assert(simulatedSecureInput && !ctl.candidatesVisible && !ctl.session.hasActiveComposition);
            simulatedSecureInput = NO;
        } else {
            assert(!other.turnMutations);
        }
        if (mode == ReadFailed) {
            assert(handled && ctl.candidatesVisible);
            for (NSString *key in @[@"1",@"\r",@" "]) {
                assert(sendServerKey(ctl,client,key) && !other.turnMutations && ctl.candidatesVisible);
            }
            client.target = doc;
            assert(sendServerKey(ctl,client,@" ") && doc.insertCalls == 1);
        }
        [ctl inputControllerWillClose];
    }
}

static void checkWebCommitRetry(Engine *engine) {
    enum { NoRange, RangeException, TextException, NoCaret };
    for (int failure = NoRange; failure <= NoCaret; ++failure) {
        for (NSString *key in @[@" ",@"1",@"\r"]) {
            Document *doc = [Document new];
            doc.text = @"";
            _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
            client.target = doc;
            QingInputController *ctl = serverController(engine,client,nil);
            assert(sendServerKey(ctl,client,@"a") && sendServerKey(ctl,client,@"n"));
            doc.unavailableMarkedRange = failure == NoRange;
            doc.throwMarkedRangeCount = failure == RangeException ? 20 : 0;
            doc.throwAttributedSubstringCount = failure == TextException ? 20 : 0;
            if (failure == NoCaret) {
                doc.nilAttributedSubstringCount = 20;
                doc.useOverrideSelectedRange = YES;
                doc.overrideSelectedRange = NSMakeRange(NSNotFound,0);
            }
            assert(sendServerKey(ctl,client,key));
            assert(!doc.turnMutations && ctl.candidatesVisible && [ctl.session.raw isEqual:@"an"]);
            doc.unavailableMarkedRange = NO;
            doc.useOverrideSelectedRange = NO;
            doc.throwMarkedRangeCount = doc.throwAttributedSubstringCount = 0;
            assert(sendServerKey(ctl,client,key));
            assert(doc.insertCalls == 1 && !doc.marked.length);
            assert([doc.text isEqual:([key isEqual:@"\r"] ? @"an" : @"安")]);
            [ctl inputControllerWillClose];
        }
    }
}

static void checkWebRetryGuards(Engine *engine) {
    enum { Persistent, FarMove, LeftThree, RightThree, DistantCaret, Overlap };
    for (int mode = Persistent; mode <= Overlap; ++mode) {
        Document *doc = [Document new];
        doc.text = mode == LeftThree ? @"前😀" : @"前文";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = serverController(engine,client,nil);
        assert(sendServerKey(ctl,client,@"a") && sendServerKey(ctl,client,@"n"));
        if (mode == Persistent) {
            doc.unavailableMarkedRange = YES;
            for (int i = 0; i < 4; ++i) {
                assert(sendServerKey(ctl,client,@" ") && ctl.candidatesVisible && !doc.turnMutations);
            }
            assert(![ctl handleEvent:keyDownEvent(kVK_Space,@" ",NSEventModifierFlagCommand,
                                                  gSimEventClock += 0.03) client:client]);
            assert(![ctl handleEvent:keyDownEvent(kVK_LeftArrow,@"\uF702",0,gSimEventClock += 0.03) client:client]);
            assert(![ctl handleEvent:keyDownEvent(kVK_Escape,@"\x1b",0,gSimEventClock += 0.03) client:client]);
            assert(!ctl.candidatesVisible && !ctl.session.hasActiveComposition && !doc.turnMutations);
            doc.unavailableMarkedRange = NO;
            doc.marked = @"";
            assert(sendServerKey(ctl,client,@"n") && [doc.marked isEqual:@"n"]);
        } else {
            doc.nilAttributedSubstringCount = 20;
            if (mode == FarMove) doc.text = @"一段完全不同的前文";
            else if (mode == LeftThree) doc.text = @"";
            else if (mode == RightThree) doc.text = @"前文后😀";
            else {
                doc.marked = @"a";
                doc.useOverrideSelectedRange = YES;
                doc.overrideSelectedRange = mode == DistantCaret ? NSMakeRange(0,0) : NSMakeRange(1,2);
            }
            assert(!sendServerKey(ctl,client,@" ") && !doc.turnMutations);
        }
        assert(!doc.insertCalls);
        [ctl inputControllerWillClose];
    }
}

static void checkConflictingWebCommit(Engine *engine) {
    for (NSString *key in @[@" ",@"1",@"\r"]) {
        Document *doc = [Document new];
        doc.text = @"前";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = serverController(engine,client,nil);
        for (NSString *letter in @[@"a",@"n",@"g"]) assert(sendServerKey(ctl,client,letter));
        NSString *saved = doc.marked;
        doc.marked = @"shi";
        for (int i = 0; i < 10; ++i) {
            assert(!sendServerKey(ctl,client,key) && !doc.turnMutations && [doc.marked isEqual:@"shi"]);
        }
        doc.marked = saved;
        assert(sendServerKey(ctl,client,key) && doc.insertCalls == 1 && !doc.marked.length);
        [ctl inputControllerWillClose];
    }
}

static void checkLiveMarkRecovery(Engine *engine) {
    typedef NS_ENUM(int, Case) {
        ShortRange, ShortStale, TwoKeysBehind, ShiftLeft, ShiftRight, OldCaret, LateEcho, UnrelatedShort,
        ClickSame, ClickEmpty, SwitchCaret, SwitchSuffix, ClickOther, SwitchDuringProbe
    };
    for (Case test = ShortRange; test <= SwitchDuringProbe; ++test) {
        Document *a = [Document new], *b = [Document new];
        a.text = b.text = @"前文";
        a.staleSubstring = test != ShortRange && test != LateEcho && test != ShiftLeft;
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = a;
        QingInputController *ctl = serverController(engine,client,nil);
        assert(sendServerKey(ctl,client,@"a") && sendServerKey(ctl,client,@"n"));
        void (^oldClick)(NSInteger) = ctl.candidateClickHandler;
        assert(oldClick && ctl.candidatesVisible);
        if (test == TwoKeysBehind) {
            assert(sendServerKey(ctl,client,@"g"));
            a.marked = @"a";
            __weak Document *doc = a;
            a.onSelectedRangeQuery = ^{ doc.marked = @"ang"; };
            assert(sendServerKey(ctl,client,@" ") && a.insertCalls == 1 && !a.marked.length);
            [ctl inputControllerWillClose];
            continue;
        }
        if (test == ShortRange || test == ShortStale) a.marked = @"a";
        if (test == ShiftLeft) a.text = @"前";
        if (test == ShiftRight) a.text = @"前文多";
        if (test == OldCaret) {
            a.useOverrideSelectedRange = YES;
            a.overrideSelectedRange = NSMakeRange(3,0);
        }
        if (test == LateEcho) a.staleSubstringCount = 1;
        if (test == UnrelatedShort) {
            a.staleSubstring = NO;
            a.marked = @"q";
            assert(!sendServerKey(ctl,client,@" ") && !a.turnMutations);
            assert([ctl.session.raw isEqual:@"an"]);
            a.marked = @"an";
        }
        if (test == ClickSame || test == ClickEmpty) {
            ++ctl.simulatedMouseDownCount;
            if (test == ClickEmpty) client.target = b;
            assert(sendServerKey(ctl,client,@"n"));
            oldClick(0);
            assert(ctl.candidatesVisible && [client.target.marked isEqual:@"n"]);
            for (NSString *key in @[@"i",@"h",@"a",@"o",@" "]) assert(sendServerKey(ctl,client,key));
            assert([client.target.text isEqual:@"前文你好"] && client.target.insertCalls == 1);
        } else if (test >= SwitchCaret) {
            b.marked = @"ni";
            b.useOverrideSelectedRange = test == SwitchSuffix;
            b.overrideSelectedRange = NSMakeRange(4,7);
            if (test == ClickOther) ++ctl.simulatedMouseDownCount;
            if (test == SwitchDuringProbe) a.onSelectedRangeQuery = ^{ client.target = b; };
            else client.target = b;
            assert(!sendServerKey(ctl,client,test == ClickOther ? @"n" : @" "));
            oldClick(0);
            assert(!b.turnMutations && !b.insertCalls && [b.marked isEqual:@"ni"]);
            assert(!sendServerKey(ctl,client,@"n") && !b.turnMutations);
            b.marked = @"";
            b.useOverrideSelectedRange = NO;
            assert(sendServerKey(ctl,client,@"n") && [b.marked isEqual:@"n"]);
        } else {
            NSString *expected = [a.text stringByAppendingString:@"安"];
            NSUInteger reads = a.attributedSubstringCalls;
            assert(sendServerKey(ctl,client,test == ShiftRight ? @"1" : @" "));
            if (test == LateEcho) assert(a.attributedSubstringCalls == reads + 2);
            assert([a.text isEqual:expected] && a.insertCalls == 1 && !a.marked.length);
            a.useOverrideSelectedRange = NO;
            for (NSString *key in @[@"n",@"i",@"h",@"a",@"o",@" "]) assert(sendServerKey(ctl,client,key));
            assert([a.text isEqual:[expected stringByAppendingString:@"你好"]]);
        }
        [ctl inputControllerWillClose];
    }
}

static void checkLateMarkAnchor(Engine *engine) {
    typedef NS_ENUM(int, Scenario) {
        DelayedRange, DelayedEcho, DelayedShift, ConflictingEcho, Shift, ShiftLag, ShiftLeftLag,
        SwitchOnLetter, SwitchOnSpace, SwitchOnClick, SwitchOnShift, SwitchDuringCaretRead
    };
    for (Scenario test = DelayedRange; test <= SwitchDuringCaretRead; ++test) {
        Document *doc = [Document new], *other = [Document new];
        doc.text = other.text = @"前文";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = serverController(engine,client,nil);
        BOOL delayed = test <= ConflictingEcho || test >= SwitchOnLetter;
        doc.omitMarkedRange = delayed;
        doc.staleSubstring = test == ShiftLag || test == ShiftLeftLag;
        assert(sendServerKey(ctl,client,@"a"));
        if (delayed) assert(!ctl.session.markedClientRangeSupported);
        doc.omitMarkedRange = NO;
        if (test >= SwitchOnLetter) {
            other.marked = @"q";
            if (test == SwitchOnShift) other.text = @"更长的前文";
            if (test == SwitchDuringCaretRead) {
                doc.omitMarkedRange = YES;
                doc.onSelectedRangeQuery = ^{ client.target = other; };
            } else client.target = other;
            if (test == SwitchOnClick) ctl.candidateClickHandler(0);
            else assert(!sendServerKey(ctl,client,test == SwitchOnLetter ? @"n" : @" "));
            assert(!other.turnMutations && [other.marked isEqual:@"q"]);
            other.marked = @"";
            assert(sendServerKey(ctl,client,@"n") && [other.marked isEqual:@"n"]);
        } else {
            if (test == DelayedEcho) doc.staleSubstringCount = 1;
            if (test == DelayedShift) doc.text = @"新的前文";
            if (test == ConflictingEcho) {
                doc.staleSubstring = YES;
                assert(!sendServerKey(ctl,client,@"n") && !doc.turnMutations);
                assert([ctl.session.raw isEqual:@"a"]);
                doc.staleSubstring = NO;
            }
            assert(sendServerKey(ctl,client,@"n") && ctl.session.markedClientRangeSupported);
            if (test == Shift || test == ShiftLag) doc.text = @"更新后的前文";
            if (test == ShiftLeftLag) doc.text = @"";
            NSString *expected = [doc.text stringByAppendingString:@"安"];
            assert(sendServerKey(ctl,client,@" "));
            assert([doc.text isEqual:expected] && doc.insertCalls == 1);
        }
        [ctl inputControllerWillClose];
    }
}

static void checkRestartAfterNavigation(Engine *engine) {
    for (int manual = 0; manual < 2; ++manual) {
        for (int foreign = 0; foreign < 2; ++foreign) {
            _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
            Document *doc = [Document new];
            doc.text = @"前文";
            client.target = doc;
            QingInputController *ctl = serverController(engine,client,nil);
            assert(sendServerKey(ctl,client,@"a") && sendServerKey(ctl,client,@"n"));
            ++ctl.simulatedMouseDownCount;
            NSEvent *left = keyDownEvent(kVK_LeftArrow,@"\uF702",0,gSimEventClock+=0.03);
            assert(![ctl handleEvent:left client:client]);
            if (manual) [ctl recoverBlockedInput:nil];
            ++ctl.simulatedMouseDownCount;
            if (foreign) {
                Document *other = [Document new];
                other.text = doc.text;
                other.marked = @"ni";
                client.target = other;
                assert(!sendServerKey(ctl,client,@"n") && !other.turnMutations);
                assert([other.marked isEqual:@"ni"]);
            } else {
                assert(!sendServerKey(ctl,client,@" ") && !doc.turnMutations);
                doc.nilAttributedSubstringCount = 2;
                assert(!sendServerKey(ctl,client,@"n") && !doc.turnMutations);
                assert(sendServerKey(ctl,client,@"n") && [doc.marked isEqual:@"n"]);
                for (NSString *key in @[@"i",@"h",@"a",@"o",@" "]) assert(sendServerKey(ctl,client,key));
                assert([doc.text isEqual:@"前文你好"] && doc.insertCalls == 1);
            }
            [ctl inputControllerWillClose];
        }
    }
}

static void checkMissingActivation(Engine *engine) {
    for (int returning = 0; returning < 3; ++returning) {
        _IPMDServerClientWrapperTestMock *a = [_IPMDServerClientWrapperTestMock new];
        _IPMDServerClientWrapperTestMock *b = [_IPMDServerClientWrapperTestMock new];
        a.target = [Document new];
        b.target = [Document new];
        a.target.text = b.target.text = @"";
        InputModes *modes = [[InputModes alloc] initWithDefaults:nil];
        QingInputController *ctl = serverController(engine,a,modes);
        // A missed activation is only a hypothesis until the proposed
        // client can accept a composition. A failed handoff must not retire A.
        b.target.marked = @"ni";
        NSUInteger generation = ctl.session.clientGeneration;
        assert(!sendServerKey(ctl,b,@"n") && !b.target.turnMutations);
        assert(ctl.session.clientGeneration == generation && [ctl.session isBoundToClient:a]);
        b.target.throwNextMarkedRange = YES;
        assert(!sendServerKey(ctl,b,@"n") && !b.target.turnMutations);
        assert(ctl.session.clientGeneration == generation && [ctl.session isBoundToClient:a]);
        assert(sendServerKey(ctl,a,@"a") && sendServerKey(ctl,a,@" "));
        assert(a.target.insertCalls == 1 && [b.target.marked isEqual:@"ni"]);
        a.target.text = b.target.marked = @"";
        a.target.turnMutations = 0;
        if (returning) {
            [ctl deactivateServer:a];
            [ctl activateServer:b];
            if (returning == 1) [ctl deactivateServer:b];
            else {
                NSEvent *late = keyDownEvent(0,@"x",0,gSimEventClock - 1);
                assert(![ctl handleEvent:late client:a] && [ctl.session isBoundToClient:b]);
            }
        }
        _IPMDServerClientWrapperTestMock *next = returning ? a : b;
        _IPMDServerClientWrapperTestMock *other = returning ? b : a;
        assert(!sendServerKey(ctl,next,@" ") && !next.target.turnMutations);
        if (returning) {
            next.target.marked = @"other";
            assert(!sendServerKey(ctl,next,@"n") && !next.target.turnMutations);
            next.target.marked = @"";
        }
        assert(sendServerKey(ctl,next,@"n") && ctl.candidatesVisible);
        assert(!sendServerKey(ctl,other,@"x") && [ctl.session.raw isEqual:@"n"]);
        for (NSString *key in @[@"i",@"h",@"a",@"o",@" "]) assert(sendServerKey(ctl,next,key));
        assert([next.target.text isEqual:@"你好"] && !other.target.turnMutations);
        simulatedSecureInput = YES;
        assert(!sendServerKey(ctl,next,@"a") && !next.target.turnMutations);
        assert([modes.statusText containsString:@"安全输入"] && !modes.useEnglish);
        simulatedSecureInput = NO;
        assert(sendServerKey(ctl,next,@"a") && [modes.statusText containsString:@"中文输入"]);
        [ctl inputControllerWillClose];
        assert(!sendServerKey(ctl,other,@"a"));
    }
}

static void checkServerFailures(Engine *engine) {
    // A failed read is not a focus change. Repeated failures must not turn
    // the next letter into a replacement for a mark we cannot verify.
    for (int failure = 0; failure < 3; ++failure) {
        Document *doc = [Document new];
        doc.text = @"";
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        assert([ctl handleEvent:keyDownEvent(0,@"n",0,1) client:client]);
        doc.unavailableMarkedRange = failure == 0;
        doc.throwMarkedRangeCount = failure == 1 ? 100 : 0;
        doc.throwAttributedSubstringCount = failure == 2 ? 100 : 0;
        for (int i = 0; i < 50; ++i) {
            doc.turnMutations = 0;
            assert(![ctl handleEvent:keyDownEvent(0,@"a",0,2+i) client:client]);
            assert([doc.marked isEqual:@"n"] && doc.setMarkedCalls == 1 && !doc.insertCalls);
        }
        doc.unavailableMarkedRange = NO;
        doc.throwMarkedRangeCount = doc.throwAttributedSubstringCount = 0;
        for (NSString *key in @[@"i",@"h",@"a",@"o",@" "]) {
            doc.turnMutations = 0;
            assert([ctl handleEvent:keyDownEvent(0,key,0,55) client:client]);
        }
        assert([doc.text isEqual:@"你好"] && doc.insertCalls == 1);
        [ctl inputControllerWillClose];
    }
    for (int action = 0; action < 6; ++action) {
        Document *doc = [Document new];
        doc.text = @"";
        doc.noCaret = YES;
        _IPMDServerClientWrapperTestMock *client = [_IPMDServerClientWrapperTestMock new];
        client.target = doc;
        QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine
            ranker:nil learning:[[LearnedWords alloc] initWithPath:@":memory:"] modes:nil client:(id)client];
        [ctl setSimulatesServerClientTracking:YES];
        [ctl activateServer:client];
        doc.failNextSetMarked = action == 0 || action == 2;
        doc.failAfterMark = action == 1;
        if (action == 2) doc.unavailableMarkedRange = YES;
        if (action == 4) {
            __weak Document *weakDoc = doc;
            doc.onCaretQuery = ^{
                weakDoc.marked = @"";
                [ctl commitComposition:client];
            };
        }
        if (action == 5) doc.onCaretQuery = ^{ ++ctl.simulatedMouseDownCount; };
        assert([ctl handleEvent:keyDownEvent(0,@"d",0,1) client:client]);
        if (action == 5) {
            assert(!doc.marked.length && !doc.setMarkedCalls && !doc.insertCalls && !ctl.candidatesVisible);
            assert([ctl handleEvent:keyDownEvent(0,@"d",0,2) client:client]);
        }
        if (action == 1 || action == 2) {
            assert(doc.setMarkedCalls == (action == 1 ? 1u : 0u) && !doc.insertCalls);
            assert(!ctl.session.raw.length);
        } else {
            assert([doc.marked isEqual:@"d"] && doc.setMarkedCalls == 1);
            for (NSString *key in @[@"a",@"n",@"d",@"u"]) {
                doc.turnMutations = 0;
                assert([ctl handleEvent:keyDownEvent(0,key,0,2) client:client]);
            }
            assert(doc.caretQueryCalls == (action == 5 ? 2u : 1u));
            doc.turnMutations = 0;
            doc.failAfterMutatingInsert = action == 3;
            ctl.candidateClickHandler(0);
            assert([doc.text isEqual:@"单独"] && doc.insertCalls == 1);
        }
        [ctl inputControllerWillClose];
    }
}
