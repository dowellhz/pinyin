static void verifyMarkedAnchorLifetime(void) {
    QPMarkedAnchorState a = {}, b = {};
    NSString *left = @"一二三四五六七八九十甲乙丙丁戊己庚辛";
    QPCaptureMarkedAnchorOrigin(&a, left, @"后文");
    QPCaptureMarkedAnchorOrigin(&b, left, @"后文");
    assert(!QPAnchorTagEqual(a.before, b.before));
    QPUpdateMarkedAnchorPending(&a, @"a");
    QPUpdateMarkedAnchorPending(&a, @"an");
    NSString *old = [left stringByAppendingString:@"a"];
    NSString *current = [left stringByAppendingString:@"an"];
    assert(QPMarkedAnchorMatchesActiveBefore(&a, current));
    assert(!QPMarkedAnchorMatchesActiveBefore(&a, @"其他an"));
    assert(QPMarkedAnchorMatchesSurroundingContext(&a, left, @"后文", YES, YES, NO));
    assert(QPMarkedAnchorMatchesSurroundingContext(&a, old, @"后文", YES, YES, YES));
    assert(!QPMarkedAnchorMatchesSurroundingContext(&a, old, @"后文", YES, YES, NO));
    assert(!QPMarkedAnchorMatchesSurroundingContext(&a, current, @"别处", YES, YES, NO));
    assert(!QPMarkedAnchorMatchesSurroundingContext(&a, @"", @"", YES, NO, YES));
    QPClearMarkedAnchor(&a);
    QPClearMarkedAnchor(&b);
    for (size_t i = 0; i < sizeof(a); ++i) assert(((const unsigned char *)&a)[i] == 0);
    assert(!QPMarkedAnchorMatchesActiveBefore(&a, current));
}
