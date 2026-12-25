// Compare the packed hot path with a string implementation. No model or
// macOS input client is needed for this test.
#include "ShortEdits.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

static uint64_t pack(const char *s) {
    uint64_t v = 0;
    while (*s) v = (v << 5) | (*s++ - 'a' + 1);
    return v;
}

static void unpack(char *s, uint32_t code) {
    int len = shortLength(code);
    assert(len >= 1 && len <= 6);
    s[len] = 0;
    while (len) {
        assert((code & 31) >= 1 && (code & 31) <= 26);
        s[--len] = 'a' - 1 + (code & 31);
        code >>= 5;
    }
}

static int reference(const char *a, const char *b) {
    int n = (int)strlen(a), m = (int)strlen(b);
    if (!strcmp(a,b)) return 0;
    if (n == m) {
        int i = 0;
        while (a[i] == b[i]) ++i;
        if (!strcmp(a+i+1,b+i+1)) return strchr(adjacent[a[i]-'a'], b[i]) ? 5 : 0;
        return i+1 < n && a[i] == b[i+1] && a[i+1] == b[i] && !strcmp(a+i+2,b+i+2);
    }
    if (abs(n-m) != 1) return 0;
    const char *longer = n > m ? a : b, *other = n > m ? b : a;
    int len = (int)strlen(longer);
    for (int i = 0; i < len; ++i) {
        if (strncmp(longer,other,i) || strcmp(longer+i+1,other+i)) continue;
        if (longer[i] == longer[i+1]) return 1;
        if (i == 1 && longer[1] == 'h' && strchr("scz",longer[0]) && len > 2) return 1;
        if (i == len-1 && len >= 3 && longer[i] == 'g' &&
            longer[i-1] == 'n' && strchr("aei",longer[i-2])) return 1;
        return n < m ? 7 : 0;
    }
    return 0;
}

static void check(const char *a, const char *b) {
    uint64_t expected = pack(b);
    assert(expected <= UINT32_MAX);
    assert(shortPenalty(pack(a), (int)strlen(a), (uint32_t)expected, (int)strlen(b)) == reference(a,b));
}

static void checkPair(const ShortIndex *db, const char *keys, const char *left, const char *right) {
    char clean[13];
    snprintf(clean,sizeof(clean),"%s%s",left,right);
    ShortList exact = {0};
    shortWalk(db,&exact,clean,(int)strlen(clean),0,
              (1u << strlen(left)) | (1u << strlen(clean)),0,0,0);
    assert(exact.count);
    ShortChoices choices = {0};
    shortRepairs(db,keys,(int)strlen(keys),&choices);
    assert(choices.count > 0 && choices.count <= ShortRepairs);
    int found = 0;
    for (int i = 0; i < choices.count; ++i) {
        if (choices.items[i] == exact.items[0]) found = 1;
        if (i) assert(choices.scores[i-1] >= choices.scores[i]);
        for (int j = 0; j < i; ++j)
            assert(memcmp(choices.items[i]->text,choices.items[j]->text,4));
    }
    assert(found);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    FILE *file = fopen(argv[1],"rb");
    assert(file && fseek(file,0,SEEK_END) == 0);
    long length = ftell(file);
    assert(length > 16);
    rewind(file);
    void *data = malloc((size_t)length);
    assert(data && fread(data,1,(size_t)length,file) == (size_t)length);
    fclose(file);
    ShortIndex db = shortIndex(data,(size_t)length);
    assert(db.words && db.soundCount <= 512 && !shortLength(0));
    for (unsigned i = 0; i < db.soundCount; ++i) {
        char sound[7], typed[8];
        unpack(sound,db.sounds[i].key);
        assert(pack(sound) == db.sounds[i].key);
        for (unsigned j = 0; j < db.soundCount; ++j) {
            unpack(typed,db.sounds[j].key);
            check(typed,sound);
        }
        for (size_t j = 0; j < strlen(sound); ++j) {
            strcpy(typed,sound);
            strcpy(typed+j+1,sound+j);
            check(typed,sound);
            strcpy(typed+j,sound+j+1);
            check(typed,sound);
            strcpy(typed,sound);
            if (sound[j+1]) {
                typed[j] = sound[j+1];
                typed[j+1] = sound[j];
                check(typed,sound);
                typed[j+1] = sound[j+1];
            }
            for (char c = 'a'; c <= 'z'; ++c) {
                typed[j] = c;
                check(typed,sound);
            }
        }
    }
    checkPair(&db,"nihhao","ni","hao");
    checkPair(&db,"nihoa","ni","hao");
    checkPair(&db,"nhiao","ni","hao"); // across the syllable boundary
    checkPair(&db,"nihso","ni","hao");
    checkPair(&db,"zhonguo","zhong","guo");
    checkPair(&db,"sijie","shi","jie");
    checkPair(&db,"fenjing","feng","jing");
    ShortChoices empty = {0};
    shortRepairs(&db,"abc",3,&empty);
    shortRepairs(&db,"abcdefghijklmno",15,&empty);
    db.soundCount = 513;
    shortRepairs(&db,"nihoa",5,&empty);
    assert(!empty.count);
    free(data);
    puts("Packed syllables and short-word repairs OK");
    return 0;
}
