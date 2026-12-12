// Copyright (c) 2022 and onwards The McBopomofo Authors.
//
// Permission is hereby granted, free of charge, to any person
// obtaining a copy of this software and associated documentation
// files (the "Software"), to deal in the Software without
// restriction, including without limitation the rights to use,
// copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following
// conditions:
//
// The above copyright notice and this permission notice shall be
// included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
// EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
// OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
// HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
// WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
// FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
// OTHER DEALINGS IN THE SOFTWARE.

#import "LanguageModelManager.h"
#import "LanguageModelManager+Privates.h"
#import "Attune-Swift.h"

#include "UTF8Helper.h"
#include "AssociatedPhrasesV2.h"


static const int kUserOverrideModelCapacity = 500;
static const double kObservedOverrideHalflife = 5400.0; // 1.5 hr.

static Attune::AttuneLM gLanguageModelAttune;
static Attune::AttuneLM gLanguageModelPlainBopomofo;
static Attune::UserOverrideModel gUserOverrideModel(kUserOverrideModelCapacity, kObservedOverrideHalflife);
static Attune::VariantAnnotator gVariantAnnotator;

// 只在主執行緒使用。
static Attune::PersonalModel gPersonalModel;
static NSString *gPersonalModelPath = nil;
static BOOL gPersonalModelNeedsSaving = NO;
static const NSTimeInterval kPersonalModelSaveDelay = 3.0;

static NSString *const kUserDataTemplateName = @"template-data";
static NSString *const kUserDataPlainBopomofoTemplateName = @"template-data-plain-bpmf";
static NSString *const kExcludedPhrasesAttuneTemplateName = @"template-exclude-phrases";
static NSString *const kExcludedPhrasesPlainBopomofoTemplateName = @"template-exclude-phrases-plain-bpmf";
static NSString *const kPhraseReplacementTemplateName = @"template-phrases-replacement";
static NSString *const kTemplateExtension = @".txt";

@implementation AttuneLearnedWordContext
@synthesize before = _before;
@synthesize after = _after;

- (instancetype)initWithBefore:(NSString *)before after:(NSString *)after
{
    self = [super init];
    if (self != nil) {
        _before = [before copy];
        _after = [after copy];
    }
    return self;
}

@end

@implementation AttuneLearnedWord
@synthesize word = _word;
@synthesize contexts = _contexts;

- (instancetype)initWithWord:(NSString *)word contexts:(NSArray<AttuneLearnedWordContext *> *)contexts
{
    self = [super init];
    if (self != nil) {
        _word = [word copy];
        _contexts = [contexts copy];
    }
    return self;
}

@end

@implementation LanguageModelManager

static void LTLoadLanguageModelFile(NSString *filenameWithoutExtension, Attune::AttuneLM& lm)
{
    Class cls = NSClassFromString(@"AttuneInputMethodController");
    NSString *dataPath = [[NSBundle bundleForClass:cls] pathForResource:filenameWithoutExtension ofType:@"txt"];
    lm.loadLanguageModel(dataPath.UTF8String);
}

// 前後詞搭配只用於自動選字的模式。傳統注音逐字選字，不需要。
static void LTLoadContextModel(Attune::AttuneLM& lm)
{
    Class cls = NSClassFromString(@"AttuneInputMethodController");
    NSString *dataPath = [[NSBundle bundleForClass:cls] pathForResource:@"data-context" ofType:@"txt"];
    lm.loadContextModel(dataPath.UTF8String);
}

static void LTLoadAssociatedPhrases(Attune::AttuneLM& lm)
{
    Class cls = NSClassFromString(@"AttuneInputMethodController");
    NSString *dataPath = [[NSBundle bundleForClass:cls] pathForResource:@"associated-phrases-v2" ofType:@"txt"];
    lm.loadAssociatedPhrasesV2(dataPath.UTF8String);
}

static void LTLoadVariantAnnotatorData()
{
    Class cls = NSClassFromString(@"AttuneInputMethodController");
    NSString *puaDataPath = [[NSBundle bundleForClass:cls] pathForResource:@"bpmfvs-pua" ofType:@"txt"];
    if (puaDataPath == nil) {
        NSLog(@"Error: No PUA data found in bundle");
        return;
    }

    NSString *variantsDataPath = [[NSBundle bundleForClass:cls] pathForResource:@"bpmfvs-variants" ofType:@"txt"];
    if (variantsDataPath == nil) {
        NSLog(@"Error: No variants data found in bundle");
        return;
    }

    BOOL puaLoaded = gVariantAnnotator.loadPUAFile(puaDataPath.UTF8String);
    BOOL variantsLoaded = gVariantAnnotator.loadVariantsFile(variantsDataPath.UTF8String);
    if (!gVariantAnnotator.loaded()) {
        NSLog(@"Error: VariantAnnotator not ready, puaLoaded: %d, variantsLoaded: %d", puaLoaded, variantsLoaded);
    }
}

+ (void)loadDataModels
{
    if (!gLanguageModelAttune.isDataModelLoaded()) {
        LTLoadLanguageModelFile(@"data", gLanguageModelAttune);
    }
    if (!gLanguageModelAttune.isAssociatedPhrasesV2Loaded()) {
        LTLoadAssociatedPhrases(gLanguageModelAttune);
    }
    if (!gLanguageModelAttune.isContextModelLoaded()) {
        LTLoadContextModel(gLanguageModelAttune);
    }

    if (!gLanguageModelPlainBopomofo.isDataModelLoaded()) {
        LTLoadLanguageModelFile(@"data-plain-bpmf", gLanguageModelPlainBopomofo);
    }
    if (!gLanguageModelPlainBopomofo.isAssociatedPhrasesV2Loaded()) {
        LTLoadAssociatedPhrases(gLanguageModelPlainBopomofo);
    }
    if (!gVariantAnnotator.loaded()) {
        LTLoadVariantAnnotatorData();
    }
}

+ (void)loadDataModel:(InputMode)mode
{
    if ([mode isEqualToString:InputModeBopomofo]) {
        if (!gLanguageModelAttune.isDataModelLoaded()) {
            LTLoadLanguageModelFile(@"data", gLanguageModelAttune);
        }
        if (!gLanguageModelAttune.isContextModelLoaded()) {
            LTLoadContextModel(gLanguageModelAttune);
        }
        if (!gVariantAnnotator.loaded()) {
            LTLoadVariantAnnotatorData();
        }
    }

    if ([mode isEqualToString:InputModePlainBopomofo]) {
        if (!gLanguageModelPlainBopomofo.isDataModelLoaded()) {
            LTLoadLanguageModelFile(@"data-plain-bpmf", gLanguageModelPlainBopomofo);
        }
        if (!gVariantAnnotator.loaded()) {
            LTLoadVariantAnnotatorData();
        }
    }
}

+ (void)loadUserPhrasesWithPlainBopomofoEnabled:(BOOL)userPhraseForPlainBopomofo
{
    gLanguageModelAttune.loadUserPhrases([self userPhrasesDataPathAttune].UTF8String, [self excludedPhrasesDataPathAttune].UTF8String);
    gLanguageModelPlainBopomofo.loadUserPhrases(userPhraseForPlainBopomofo ? [self userPhrasesDataPathPlainBopomofo].UTF8String : NULL,
        [self excludedPhrasesDataPathPlainBopomofo].UTF8String);
}

+ (void)loadUserPhraseReplacement
{
    gLanguageModelAttune.loadPhraseReplacementMap([self phraseReplacementDataPathAttune].UTF8String);
}

+ (void)setupDataModelValueConverter
{
    auto macroConverter = [](const std::string& input) {
        NSString *inputText = @(input.c_str());
        NSString *handled = [[InputMacroController shared] handle:inputText];
        return std::string(handled.UTF8String);
    };

    gLanguageModelAttune.setMacroConverter(macroConverter);
}

+ (BOOL)checkIfUserDataFolderExists
{
    NSString *folderPath = [self dataFolderPath];
    BOOL isFolder = NO;
    BOOL folderExist = [[NSFileManager defaultManager] fileExistsAtPath:folderPath isDirectory:&isFolder];
    if (folderExist && !isFolder) {
        NSError *error = nil;
        [[NSFileManager defaultManager] removeItemAtPath:folderPath error:&error];
        if (error) {
            NSLog(@"Failed to remove folder %@", error);
            return NO;
        }
        folderExist = NO;
    }
    if (!folderExist) {
        NSError *error = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:folderPath withIntermediateDirectories:YES attributes:nil error:&error];
        if (error) {
            NSLog(@"Failed to create folder %@", error);
            return NO;
        }
    }
    return YES;
}

+ (BOOL)ensureFileExists:(NSString *)filePath populateWithTemplate:(NSString *)templateBasename extension:(NSString *)ext
{
    if (![[NSFileManager defaultManager] fileExistsAtPath:filePath]) {

        NSURL *templateURL = [[NSBundle mainBundle] URLForResource:templateBasename withExtension:ext];
        NSData *templateData;
        if (templateURL) {
            templateData = [NSData dataWithContentsOfURL:templateURL];
        } else {
            templateData = [@"" dataUsingEncoding:NSUTF8StringEncoding];
        }

        BOOL result = [templateData writeToFile:filePath atomically:YES];
        if (!result) {
            NSLog(@"Failed to write file");
            return NO;
        }
    }
    return YES;
}

+ (BOOL)checkIfUserLanguageModelFilesExist
{
    if (![self checkIfUserDataFolderExists]) {
        return NO;
    }
    if (![self ensureFileExists:[self userPhrasesDataPathAttune] populateWithTemplate:kUserDataTemplateName extension:kTemplateExtension]) {
        return NO;
    }
    if (![self ensureFileExists:[self userPhrasesDataPathPlainBopomofo] populateWithTemplate:kUserDataPlainBopomofoTemplateName extension:kTemplateExtension]) {
        return NO;
    }
    if (![self ensureFileExists:[self excludedPhrasesDataPathAttune] populateWithTemplate:kExcludedPhrasesAttuneTemplateName extension:kTemplateExtension]) {
        return NO;
    }
    if (![self ensureFileExists:[self excludedPhrasesDataPathPlainBopomofo] populateWithTemplate:kExcludedPhrasesPlainBopomofoTemplateName extension:kTemplateExtension]) {
        return NO;
    }
    if (![self ensureFileExists:[self phraseReplacementDataPathAttune] populateWithTemplate:kPhraseReplacementTemplateName extension:kTemplateExtension]) {
        return NO;
    }
    return YES;
}

+ (BOOL)checkIfUserPhraseExist:(NSString *)userPhrase key:(NSString *)key NS_SWIFT_NAME(checkIfExist(userPhrase:key:))
{
    std::string unigramKey(key.UTF8String);
    auto unigrams = gLanguageModelAttune.getUnigrams(unigramKey);
    std::string userPhraseString(userPhrase.UTF8String);
    for (const auto& unigram : unigrams) {
        if (unigram.value() == userPhraseString) {
            return YES;
        }
    }
    return NO;
}

+ (BOOL)_checkIfPhrase:(NSString *)phrase existAtPath:(NSString *)path
{
    NSString *exactPhrase = nil;
    NSString *key = nil;
    NSArray *components = [phrase componentsSeparatedByString:@" "];
    if (components.count != 2) {
        return NO;
    }
    exactPhrase = components[0];
    key = components[1];

    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        return NO;
    }
    NSError *error = nil;
    NSString *content = [[NSString alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] encoding:NSUTF8StringEncoding error:&error];
    if (error != nil) {
        return NO;
    }
    NSArray *lines = [content componentsSeparatedByString:@"\n"];
    for (NSString *line in lines) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSArray *lineComponents = [trimmed componentsSeparatedByString:@" "];
        if (lineComponents.count != 2) {
            continue;
        }
        if ([lineComponents[0] isEqualToString:exactPhrase] &&
            [lineComponents[1] isEqualToString:key]) {
            return YES;
        }
    }
    return NO;
}

+ (BOOL)_writePhrase:(NSString *)phrase atEndOfPath:(NSString *)path
{
    BOOL addLineBreakAtFront = NO;
    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
        NSError *error = nil;
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:&error];
        unsigned long long fileSize = [attr fileSize];
        if (!error && fileSize) {
            NSFileHandle *readFile = [NSFileHandle fileHandleForReadingAtPath:path];
            if (readFile) {
                [readFile seekToFileOffset:fileSize - 1];
                NSData *data = [readFile readDataToEndOfFile];
                const void *bytes = data.bytes;
                if (*(char *)bytes != '\n') {
                    addLineBreakAtFront = YES;
                }
                [readFile closeFile];
            }
        }
    }
    NSMutableString *currentMarkedPhrase = [NSMutableString string];
    if (addLineBreakAtFront) {
        [currentMarkedPhrase appendString:@"\n"];
    }
    [currentMarkedPhrase appendString:phrase];
    [currentMarkedPhrase appendString:@"\n"];

    NSFileHandle *writeFile = [NSFileHandle fileHandleForUpdatingAtPath:path];
    if (!writeFile) {
        return NO;
    }

    [writeFile seekToEndOfFile];
    NSData *data = [currentMarkedPhrase dataUsingEncoding:NSUTF8StringEncoding];
    [writeFile writeData:data];
    [writeFile closeFile];
    return YES;
}

+ (BOOL)_removePhrase:(NSString *)phrase atPath:(NSString *)path
{
    NSString *exactPhrase = nil;
    NSString *key = nil;
    NSArray *components = [phrase componentsSeparatedByString:@" "];
    if (components.count != 2) {
        return NO;
    }
    exactPhrase = components[0];
    key = components[1];

    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        return NO;
    }
    NSError *error = nil;
    NSString *content = [[NSString alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] encoding:NSUTF8StringEncoding error:&error];
    if (error != nil) {
        return NO;
    }
    NSArray *lines = [content componentsSeparatedByString:@"\n"];

    BOOL result = NO;
    NSMutableString *mutableString = [NSMutableString string];
    for (NSString *line in lines) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSArray *lineComponents = [trimmed componentsSeparatedByString:@" "];
        if (lineComponents.count != 2) {
            [mutableString appendString:line];
            [mutableString appendString:@"\n"];
            continue;
        }
        if ([lineComponents[0] isEqualToString:exactPhrase] &&
            [lineComponents[1] isEqualToString:key]) {
            result = YES;
            continue;
        }
        [mutableString appendString:line];
        [mutableString appendString:@"\n"];
    }
    if (result) {
        NSError *writeError;
        [mutableString writeToURL:[NSURL fileURLWithPath:path] atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
        if (writeError != nil) {
            return NO;
        }
        return YES;
    }

    return NO;
}

+ (BOOL)writeUserPhrase:(NSString *)userPhrase
{
    if (![self checkIfUserLanguageModelFilesExist]) {
        return NO;
    }

    NSString *excludePath = [self excludedPhrasesDataPathAttune];
    [self _removePhrase:userPhrase atPath:excludePath];

    NSString *includePath = [self userPhrasesDataPathAttune];
    if ([self _checkIfPhrase:userPhrase existAtPath:includePath]) {
        return NO;
    }
    BOOL result = [self _writePhrase:userPhrase atEndOfPath:includePath];

    //  We use FSEventStream to monitor the change of the user phrase folder,
    //  so we don't have to load data here.
    //  [self loadUserPhrases];
    return result;
}

+ (BOOL)removeUserPhrase:(NSString *)userPhrase
{
    if (![self checkIfUserLanguageModelFilesExist]) {
        return NO;
    }

    NSString *includePath = [self userPhrasesDataPathAttune];
    [self _removePhrase:userPhrase atPath:includePath];

    NSString *excludePath = [self excludedPhrasesDataPathAttune];
    if ([self _checkIfPhrase:userPhrase existAtPath:excludePath]) {
        return NO;
    }
    BOOL result = [self _writePhrase:userPhrase atEndOfPath:excludePath];

    //  We use FSEventStream to monitor the change of the user phrase folder,
    //  so we don't have to load data here.
    //  [self loadUserPhrases];
    return result;
}

+ (NSString *)dataFolderPath
{
    BOOL useCustomLocation = Preferences.useCustomUserPhraseLocation;
    if (!useCustomLocation) {
        return [UserPhraseLocationHelper defaultUserPhraseLocation];
    }
    return Preferences.customUserPhraseLocation;
}

+ (NSString *)userPhrasesDataPathAttune
{
    return [[self dataFolderPath] stringByAppendingPathComponent:@"data.txt"];
}

+ (NSString *)userPhrasesDataPathPlainBopomofo
{
    return [[self dataFolderPath] stringByAppendingPathComponent:@"data-plain-bpmf.txt"];
}

+ (NSString *)excludedPhrasesDataPathAttune
{
    return [[self dataFolderPath] stringByAppendingPathComponent:@"exclude-phrases.txt"];
}

+ (NSString *)excludedPhrasesDataPathPlainBopomofo
{
    return [[self dataFolderPath] stringByAppendingPathComponent:@"exclude-phrases-plain-bpmf.txt"];
}

+ (NSString *)phraseReplacementDataPathAttune
{
    return [[self dataFolderPath] stringByAppendingPathComponent:@"phrases-replacement.txt"];
}

+ (Attune::AttuneLM *)languageModelAttune
{
    return &gLanguageModelAttune;
}

+ (Attune::AttuneLM *)languageModelPlainBopomofo
{
    return &gLanguageModelPlainBopomofo;
}

+ (Attune::UserOverrideModel *)userOverrideModel
{
    return &gUserOverrideModel;
}

+ (void)startPersonalLearningWithPath:(NSString *)path
{
    gPersonalModelPath = [path copy];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (text != nil) {
        gPersonalModel.load(text.UTF8String);
    }
    gPersonalModelNeedsSaving = NO;
    [self syncPersonalLearningWithPreferences];
}

+ (void)stopPersonalLearningStorage
{
    gPersonalModelPath = nil;
    gPersonalModelNeedsSaving = NO;
}

+ (void)syncPersonalLearningWithPreferences
{
    gLanguageModelAttune.setPersonalModel(Preferences.personalLearningEnabled ? &gPersonalModel : nullptr);
}

+ (void)learnWords:(const std::vector<Attune::PersonalModel::Word>&)words
{
    if (!Preferences.personalLearningEnabled || !gPersonalModel.observe(words)) {
        return;
    }
    if (gPersonalModelNeedsSaving) {
        return;
    }
    gPersonalModelNeedsSaving = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPersonalModelSaveDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self savePersonalLearning];
    });
}

+ (void)savePersonalLearning
{
    if (!gPersonalModelNeedsSaving) {
        return;
    }
    gPersonalModelNeedsSaving = NO;
    if (gPersonalModelPath == nil) {
        return;
    }
    NSFileManager *manager = [NSFileManager defaultManager];
    [manager createDirectoryAtPath:gPersonalModelPath.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES
                         attributes:@{ NSFilePosixPermissions : @0700 }
                              error:nil];
    NSData *data = [@(gPersonalModel.serialize().c_str()) dataUsingEncoding:NSUTF8StringEncoding];
    if (![data writeToFile:gPersonalModelPath options:NSDataWritingAtomic error:nil]) {
        NSLog(@"Failed to save the personal model");
        return;
    }
    [manager setAttributes:@{ NSFilePosixPermissions : @0600 } ofItemAtPath:gPersonalModelPath error:nil];
}

+ (BOOL)clearPersonalLearning
{
    gPersonalModel.clear();
    gPersonalModelNeedsSaving = NO;
    if (gPersonalModelPath == nil || ![[NSFileManager defaultManager] fileExistsAtPath:gPersonalModelPath]) {
        return YES;
    }
    return [[NSFileManager defaultManager] removeItemAtPath:gPersonalModelPath error:nil];
}

+ (NSInteger)learnedWordCount
{
    return (NSInteger)gPersonalModel.wordCount();
}

+ (NSArray<NSString *> *)learnedWords
{
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (const auto& word : gPersonalModel.wordsByWeight()) {
        NSString *value = [NSString stringWithUTF8String:word.c_str()];
        if (value != nil) {
            [words addObject:value];
        }
    }
    return words;
}

+ (NSArray<AttuneLearnedWord *> *)learnedWordEntries
{
    NSMutableArray<AttuneLearnedWord *> *entries = [NSMutableArray array];
    for (const auto& entry : gPersonalModel.learnedEntries()) {
        NSString *word = [NSString stringWithUTF8String:entry.word.c_str()];
        if (word == nil) {
            continue;
        }
        NSMutableArray<AttuneLearnedWordContext *> *contexts = [NSMutableArray arrayWithCapacity:entry.contexts.size()];
        for (const auto& context : entry.contexts) {
            NSString *before = [NSString stringWithUTF8String:context.before.c_str()];
            NSString *after = [NSString stringWithUTF8String:context.after.c_str()];
            if (before != nil && after != nil) {
                [contexts addObject:[[AttuneLearnedWordContext alloc] initWithBefore:before after:after]];
            }
        }
        [entries addObject:[[AttuneLearnedWord alloc] initWithWord:word contexts:contexts]];
    }
    return entries;
}

+ (Attune::VariantAnnotator *)variantAnnotator
{
    return &gVariantAnnotator;
}

+ (BOOL)phraseReplacementEnabled
{
    return gLanguageModelAttune.phraseReplacementEnabled();
}

+ (void)setPhraseReplacementEnabled:(BOOL)phraseReplacementEnabled
{
    gLanguageModelAttune.setPhraseReplacementEnabled(phraseReplacementEnabled);
}

+ (nullable NSString *)readingFor:(NSString *)phrase
{
    if (!gLanguageModelAttune.isDataModelLoaded()) {
        [self loadDataModel:InputModeBopomofo];
    }

    std::string reading = gLanguageModelAttune.getReading(phrase.UTF8String);
    return !reading.empty() ? @(reading.c_str()) : nil;
}

+ (NSString *)annotateVariantForCharacters:(NSString *)inCharacters readings:(NSString *)inReadings
{
    Attune::VariantAnnotator *annotator = LanguageModelManager.variantAnnotator;
    if (!annotator || !annotator->loaded()) {
        return inCharacters;
    }

    std::string value(inCharacters.UTF8String);
    std::string readingString(inReadings.UTF8String);
    std::vector<std::string> characters = Attune::Split(value);
    std::vector<std::string> readings = Attune::AssociatedPhrasesV2::SplitReadings(readingString);

    Attune::VariantAnnotator::CombinedResult result = LanguageModelManager.variantAnnotator->annotate(characters,
                                                                                                          readings);
    return [[NSString alloc] initWithUTF8String:result.annotatedString.c_str()];
}


@end
