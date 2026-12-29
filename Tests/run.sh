#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
python3 -m unittest discover -s Tests
python3 -m unittest Training.solo.test_short_words Training.solo.test_short_eval
clang -std=c11 -ISources -O2 -Wall -Wextra -Werror Tests/ShortEdits.c -o build/short-edits-tests
build/short-edits-tests Resources/short.qps
db=build/QingPin.app/Contents/Resources/words.bin
need_build=0
if [[ ! -s "$db" || ! -f build/SmartRanker.o ]] || ! python3 Tools/smart.py --check-bundle build/QingPin.app; then
    need_build=1
else
    for src in Data/*.tsv Data/NOTICE.md Data/*-LICENSE Tools/lexicon.py; do
        if [[ "$src" -nt "$db" ]]; then need_build=1; break; fi
    done
fi
if (( need_build )); then ./build.sh; fi
# A local build can have a custom dictionary. Refresh only the test object
# when the shared ranker interface or implementation has changed since then.
ranker=build/SmartRanker.o
for src in Sources/{SmartRanker.h,SmartRanker.mm,Engine.h,CandidateTree.hpp,NativeRanker.hpp,ReadingSearch.hpp,Variant*.hpp} Tools/smart.py; do
    if [[ "$src" -nt "$ranker" ]]; then
        ranker=build/SmartRanker-tests.o
        MACOSX_DEPLOYMENT_TARGET=13.0 python3 - "$ranker" <<'PY'
from pathlib import Path
from tempfile import TemporaryDirectory
import sys
from Tools.smart import prepare

with TemporaryDirectory(dir="build") as folder:
    prepare(Path(folder), Path(sys.argv[1]))
PY
        break
    fi
done
flags=(-ISources -Wall -Wextra -Werror -fobjc-arc -O2 -framework Cocoa -framework Carbon)
./installer.sh
clang "${flags[@]}" -framework Security Sources/{Install,Registration}.m Tests/InstallTests.m -o build/install-tests
codesign --verify --deep --strict build/安装字在.app
build/install-tests build/安装字在.app/Contents/Helpers/QingPin.app
flags+=(-lsqlite3 Sources/Learning.m Sources/English.m Sources/QuickText.m)
clang "${flags[@]}" Sources/Engine.m Sources/Session.m Tests/SessionTests.m -o build/session-tests
clang "${flags[@]}" Sources/Engine.m Tools/query.m -o build/query
clang "${flags[@]}" -DQINGPIN_TESTING -DQINGPIN_NO_MAIN -framework InputMethodKit Sources/{Engine,Session,Client,Layout,Panel,InputModes,Controller,main}.m Tests/ClientTests.m -o build/client-tests
clang "${flags[@]}" Sources/{Engine,Session,Client}.m Tests/LearningTests.m -o build/learning-tests
build/learning-tests "$db"
clang "${flags[@]}" Sources/{Engine,Session,Client}.m Tests/PersonalizationTests.m -o build/personalization-tests
build/personalization-tests "$db"
clang "${flags[@]}" Sources/{Engine,Session,Client}.m Tests/SmartTests.m "$ranker" -lc++ -framework Accelerate -o build/smart-tests
build/smart-tests build/QingPin.app/Contents Tests/RankingCases.tsv
clang "${flags[@]}" Sources/{Engine,Session,Client}.m Tests/VariantTests.m "$ranker" -lc++ -framework Accelerate -o build/variant-tests
build/variant-tests build/QingPin.app/Contents
clang++ -fobjc-arc -ISources -Wall -Wextra -Werror -O2 -DQP_NATIVE_ONLY -std=c++17 -c Training/solo/native_tests.mm -o build/native-tests.o
clang "${flags[@]}" Sources/Engine.m build/native-tests.o -lc++ -framework Accelerate -o build/native-tests
build/native-tests build/QingPin.app/Contents/Resources/Smart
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
    clang "${flags[@]}" Sources/{Session,Engine,Panel,Layout}.m Tests/Preview.m -o build/preview
    build/preview "$db" build/preview.png
    build/preview "$db" build/preview-dark.png dark
    build/preview "$db" build/typing.png typing
    build/preview "$db" build/english.png english
fi
clang "${flags[@]}" Sources/{Engine,Session,Panel,Layout}.m Tests/PanelTests.m -o build/panel-tests
build/panel-tests "$db"

python3 -m unittest MobileBench.suite.test_audit MobileBench.suite.test_text_rank MobileBench.suite.test_regression
if [[ -f build/regression/dev/frozen.json ]]; then
    python3 -m MobileBench.suite.regression
else
    echo 'SKIP 离线三家对比，未配置本机参考结果，见 MobileBench/REGRESSION.md'
fi
