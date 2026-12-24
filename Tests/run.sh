#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
python3 -m unittest discover -s Tests
db=build/QingPin.app/Contents/Resources/words.bin
if [[ ! -s "$db" || ! -f build/SmartRanker.o ]]; then ./build.sh; fi
flags=(-ISources -Wall -Wextra -Werror -fobjc-arc -O2 -framework Cocoa -framework Carbon)
./installer.sh
clang "${flags[@]}" -framework Security Sources/{Install,Registration}.m Tests/InstallTests.m -o build/install-tests
codesign --verify --deep --strict build/安装轻拼.app
build/install-tests build/安装轻拼.app/Contents/Helpers/QingPin.app
flags+=(-lsqlite3 Sources/Learning.m Sources/English.m Sources/QuickText.m Sources/WritingTask.m)
clang "${flags[@]}" Sources/Engine.m Sources/Session.m Tests/SessionTests.m -o build/session-tests
clang "${flags[@]}" Sources/Engine.m Tools/query.m -o build/query
clang "${flags[@]}" Sources/{Engine,Session,Client,Layout}.m Tests/ClientTests.m -o build/client-tests
clang "${flags[@]}" Sources/{Engine,AssistantBar}.m Tests/AssistantTests.m -o build/assistant-tests
build/assistant-tests
clang -fobjc-arc -Wall -Wextra -Werror -ISources -framework Foundation Sources/WritingTask.m Tests/WritingTests.m -o build/writing-tests
build/writing-tests
clang "${flags[@]}" Sources/{Engine,Session,Client}.m Tests/LearningTests.m -o build/learning-tests
build/learning-tests "$db"
clang "${flags[@]}" Sources/{Engine,Session,Client}.m Tests/PersonalizationTests.m -o build/personalization-tests
build/personalization-tests "$db"
clang "${flags[@]}" Sources/{Engine,Session,Client}.m Tests/SmartTests.m build/SmartRanker.o -lc++ -o build/smart-tests
build/smart-tests build/QingPin.app/Contents Tests/RankingCases.tsv
clang "${flags[@]}" Sources/{Engine,Session,InputModes}.m Tests/ProductivityTests.m -o build/productivity-tests
build/productivity-tests "$db"
build/session-tests "$db"
build/client-tests "$db"
python3 Tools/lexicon.py build/small.bin
build/session-tests build/small.bin
build/client-tests build/small.bin
codesign --verify --strict build/QingPin.app
build/QingPin.app/Contents/MacOS/QingPin --check
BENCH=1 build/query "$db" nihao shijie shurufa zhongguo nh zgrm pinyinshurufa woaini jintiantianqihenhao woshizhongguoren wojintianqushanghai
if [[ "${1:-}" == --preview ]]; then
    clang "${flags[@]}" Sources/{Session,Engine,Panel,Layout,AssistantBar}.m Tests/Preview.m -o build/preview
    build/preview "$db" build/preview.png
    build/preview "$db" build/preview-dark.png dark
    build/preview "$db" build/typing.png typing
    build/preview "$db" build/english.png english
fi
clang "${flags[@]}" Sources/{Engine,Session,Panel,Layout}.m Tests/PanelTests.m -o build/panel-tests
build/panel-tests "$db"
