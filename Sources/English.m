#import "English.h"

// Use a small frequency-ordered list for modern words and preferred casing.
// The much larger system dictionary stays on disk and is searched in place.
@implementation English {
    NSData *_dictionary;
    NSDictionary<NSString *,NSString *> *_preferred;
    NSDictionary<NSString *,NSArray<NSString *> *> *_buckets;
}
- (instancetype)init {
    if (!(self = [super init])) return nil;
    _dictionary = [NSData dataWithContentsOfFile:@"/usr/share/dict/words"
                                        options:NSDataReadingMappedAlways error:nil];
    NSString *words =
    @"hello world Claude Codex ChatGPT OpenAI GitHub Google Apple Mac macOS iPhone iPad Android Swift Python "
     "JavaScript TypeScript Java Kotlin React Rust Ruby Objective-C Linux Windows Chrome Safari WeChat Slack "
     "Notion Zoom Microsoft Office Word Excel PowerPoint PowerShell VSCode Xcode SwiftUI Markdown Docker "
     "Kubernetes Redis MySQL PostgreSQL SQLite Nginx NodeJS GitLab Git JSON HTML CSS HTTP HTTPS SQL SSH API "
     "SDK URL DNS CPU GPU USB PDF VPN WiFi AI UI UX GPT LLM RAG MCP Chat DeepSeek Gemini Copilot Cursor "
     "Figma WebKit Cloudflare Amazon AWS Azure YouTube Facebook Instagram Twitter WhatsApp AirPods MacBook "
     "AirDrop iCloud iOS App AppStore AppKit Finder ChromeOS Terminal Excel OAuth ID IDE SwiftData TensorFlow "
     "PyTorch HuggingFace Ollama Homebrew npm pip Bash zsh Jira Teams Outlook Gmail OpenClaw Alibaba Tencent "
     "women men go thanks thank please welcome good morning afternoon evening night today tomorrow yesterday yes okay "
     "happy sorry help here there this these that those before after since while what when where which why "
     "who how home work office team project plan time meeting message email contact address phone number "
     "account login password system software language English Chinese China Beijing Shanghai computer code "
     "coding cool love like friend family name information study learn learning school university example "
     "application developer development design designer manager management market marketing business "
     "important possible available simple easy fast small large best right left great beautiful nice new "
     "can could would should will must have with from into about because know think want need make just "
     "some only first last then very more also really much again look forward response reply send receive "
     "review fix test tests testing build deploy release version documentation document file folder data "
     "database service server client browser front frontend backend network internet website web online "
     "offline local remote cloud storage image photo audio video camera music game media news search "
     "input output keyboard mouse window screen display size color dark light open close start stop sleep "
     "launch run install uninstall download upload update upgrade save reset select copy paste delete clear "
     "change create edit read write check confirm cancel connect disconnect success error issue bug debug "
     "debugging log logs crash timeout configuration config settings options support feature performance "
     "memory model prompt agent skill tool function class method return string value array object variable "
     "public private static interface protocol framework library package plugin module component request "
     "result event control command option shift space branch commit push pull merge main master build "
     "release stable beta backup cache token task note notes list table page order payment price report "
     "schedule calendar date weekend Monday Tuesday Wednesday Thursday Friday Saturday Sunday January "
     "February March April May June July August September October November December point status free "
     "standard default text content title description quality translation translate summary summarize "
     "voice shortcut keyboard dictionary automation automatic process processing product programming "
     "program programmer product project production international interesting especially different "
     "everyone everything something nothing always never together problem solution question answer "
     "travel hotel coffee water lunch dinner tomorrow ticket happy birthday congratulations awesome "
     "OK VIP FAQ ASAP MVP CEO CTO PRD ROI CSV ZIP XML YAML TCP UDP LAN CDN SSL HTML WebSocket URL "
     "hi the they and are you your people probably working for find now next join has had health helpful "
     "through live life long many most other over quick quickly quiet well without writing held helps "
     "helped helping helmet helicopter helper helpless worry worth wonderful works words worse better "
     "believe between both being begin big boy book bring built buy common company complete completion "
     "compare communication connection community excellent exciting experience explain expression expect "
     "extra existing exactly inside instead interview invitation thinking things thing thought though "
     "their them than tested tester technical technology tell type typing try true turn projects progress "
     "provide professional "
     "Anthropic Perplexity Qwen Kimi Grok Mistral Llama Midjourney Runway DALL-E NotebookLM Sora "
     "LangChain LangGraph LlamaIndex ComfyUI Dify vLLM Transformers Embeddings Whisper Agentic "
     "OpenRouter OpenCode DeepMind ChatGLM MiniMax Doubao Zhipu Windsurf Replit Lovable Manus "
     "Vercel Supabase Firebase Netlify Expo Flutter Dart Vue Nuxt Svelte Vite NextJS Next.js Node.js "
     "TailwindCSS Bootstrap Webpack Gradle Maven SpringBoot Django FastAPI Flask Laravel GraphQL gRPC "
     "MongoDB DynamoDB ClickHouse Elasticsearch Kafka RabbitMQ Prometheus Grafana Terraform Ansible "
     "Jenkins Postman JetBrains IntelliJ PyCharm WebStorm Vim Neovim Emacs Sublime TestFlight "
     "UIKit Metal CloudKit CoreData SwiftPM CocoaPods Rosetta xcodebuild Fastlane "
     "Brew Conda pnpm Yarn Bun Deno Golang NumPy Pandas Jupyter SciPy Matplotlib CUDA "
     "GitOps DevOps DevSecOps CI CD CLI TLS JWT REST JSONL TOML SVG WebAssembly WASM "
     "VC PE LP GP IPO ESOP SAFE IRR MOIC DPI TVPI NAV CAGR ARR MRR EBITDA SaaS PaaS IaaS "
     "KPI OKR DAU MAU CAC LTV NDA CFO COO CMO PPT DOCX XLSX ETA FYI TBD RSVP";
    NSMutableDictionary *preferred = [NSMutableDictionary dictionary], *buckets = [NSMutableDictionary dictionary];
    for (NSString *word in [words componentsSeparatedByString:@" "]) {
        NSString *key = word.lowercaseString;
        if (key.length < 2 || preferred[key]) continue;
        preferred[key] = word;
        for (NSUInteger length=1; length<=2; length++) {
            NSString *head = [key substringToIndex:length];
            if (!buckets[head]) buckets[head] = [NSMutableArray array];
            [buckets[head] addObject:key];
        }
    }
    _preferred = preferred;
    _buckets = buckets;
    return self;
}

// Binary search whole lines instead of materialising a quarter million objects.
- (NSArray<NSString *> *)systemMatches:(NSString *)key {
    if (key.length < 2 || !_dictionary.length) return @[];
    const char *bytes = _dictionary.bytes, *needle = key.UTF8String;
    size_t n = _dictionary.length, lo = 0, hi = n, len = strlen(needle);
    while (lo < hi) {
        size_t start = lo+(hi-lo)/2;
        while (start > lo && bytes[start-1] != '\n') --start;
        if (strncasecmp(bytes+start, needle, MIN(n-start,len)) < 0) {
            while (start < n && bytes[start] != '\n') ++start;
            lo = MIN(n,start+1);
        } else hi = start;
    }
    NSMutableArray *result = [NSMutableArray array];
    for (int i=0; i<12 && lo+len<=n && !strncasecmp(bytes+lo,needle,len); ++i) {
        size_t start = lo;
        while (lo < n && bytes[lo] != '\n') ++lo;
        if (lo-start <= 48) {
            NSString *word = [[NSString alloc] initWithBytes:bytes+start length:lo-start encoding:NSUTF8StringEncoding];
            if (word.length && !_preferred[word.lowercaseString]) [result addObject:word];
        }
        ++lo;
    }
    return result;
}

static void insert(NSMutableArray<Candidate *> *items, NSString *word, NSUInteger n, NSUInteger index) {
    if (!word.length) return;
    for (Candidate *item in items) if ([item.text isEqual:word]) return;
    Candidate *c = [Candidate new];
    c.text = word;
    c.consumed = n;
    [items insertObject:c atIndex:MIN(index,items.count)];
}

// English mode only searches prefixes. Never decode them as pinyin.
- (NSArray<Candidate *> *)completions:(NSString *)input {
    if (!input.length || input.length > MaxInput) return @[];
    NSString *key=input.lowercaseString;
    BOOL upper=input.length>1 && [input isEqual:input.uppercaseString];
    BOOL title=[input characterAtIndex:0]>='A' && [input characterAtIndex:0]<='Z';
    NSMutableArray<Candidate *> *items=[NSMutableArray array];
    void (^add)(NSString *)=^(NSString *word) {
        if (upper) word=word.uppercaseString;
        else if (title && [word isEqual:word.lowercaseString]) word=word.capitalizedString;
        insert(items,word,input.length,items.count);
    };
    if (_preferred[key]) add(_preferred[key]);
    NSString *head=[key substringToIndex:MIN(2,key.length)];
    for (NSString *token in _buckets[head]) {
        if ([token hasPrefix:key] && token.length>key.length) add(_preferred[token]);
        if (items.count==GridSize) break;
    }
    // For a known complete word avoid filling the row with obscure derivatives.
    if (!_preferred[key] && items.count<PageSize) {
        for (NSString *word in [self systemMatches:key]) {
            if (![word isEqual:input]) add(word);
            if (items.count==GridSize) break;
        }
    }
    return items;
}

- (void)augment:(NSMutableArray<Candidate *> *)items input:(NSString *)input
      fullPinyin:(BOOL)full decode:(NSString *(^)(NSString *))decode {
    if (input.length < 2 || input.length > MaxInput) return;
    NSString *key = input.lowercaseString;
    BOOL capitalized = ![input isEqual:key];
    BOOL simple = ![key containsString:@"'"];
    NSString *exact = _preferred[key];
    NSArray *system = simple && key.length>=3 ? [self systemMatches:key] : @[];
    if (!exact && !full && [system.firstObject isEqualToString:key]) exact = system.firstObject;
    if (exact) {
        BOOL strong = capitalized || (!full && key.length>=4);
        if (full && [@[@"github",@"claude",@"codex",@"openai",@"chatgpt"] containsObject:key]) strong=YES;
        insert(items, exact, input.length, strong ? 0 : 3);
    }
    // Look for an English span with complete Chinese on either side. Do not
    // accept a pinyin abbreviation as evidence for either Chinese fragment.
    if (!exact && key.length >= 4) {
        NSUInteger longest = 0;
        NSString *mixed = nil;
        for (NSUInteger i=0; i+2<=key.length; ++i) {
            NSString *head = [key substringWithRange:NSMakeRange(i,2)];
            for (NSString *token in _buckets[head]) {
                NSUInteger end = i+token.length;
                if (end>key.length || token.length<=longest ||
                    (token.length<4 && [token isEqual:_preferred[token]]) ||
                    [key compare:token options:0 range:NSMakeRange(i,token.length)] != NSOrderedSame) continue;
                if (full && !capitalized && decode(token)) continue;
                NSString *a = i ? decode([key substringToIndex:i]) : @"";
                NSString *b = end<key.length ? decode([key substringFromIndex:end]) : @"";
                if (!a || !b || !(a.length+b.length)) continue;
                mixed = [NSString stringWithFormat:@"%@%@%@",a,_preferred[token],b];
                longest = token.length;
            }
        }
        if (mixed) insert(items,mixed,input.length,(!full || capitalized || longest>=5) ? 0 : 2);
    }
    if (!simple) return;
    if (!exact && key.length>=6 && !full) {
        for (NSUInteger i=3; i+3<=key.length; ++i) {
            NSString *a=_preferred[[key substringToIndex:i]], *b=_preferred[[key substringFromIndex:i]];
            if (a && b) {
                insert(items,[NSString stringWithFormat:@"%@ %@",a,b],input.length,0);
                break;
            }
        }
    }
    NSUInteger pos = full && !capitalized ? PageSize : 2;
    if (!exact && !full && key.length>=3 && items.firstObject.consumed != input.length) {
        insert(items,input,input.length,0);
        pos=1;
    }

    for (NSString *token in _buckets[[key substringToIndex:2]]) {
        if (token.length > key.length && [token hasPrefix:key])
            insert(items,_preferred[token],input.length,pos++);
        if (pos >= 9) break;
    }
    pos = MAX(pos,full ? PageSize : 4);
    for (NSString *word in system) {
        if (word.length > key.length) insert(items,word,input.length,pos++);
        if (pos >= 13) break;
    }
}
@end
