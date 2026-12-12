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

#import <Foundation/Foundation.h>
#import "KeyHandler.h"

NS_ASSUME_NONNULL_BEGIN

/// 個人學習詞彙的前後搭配紀錄。
@interface AttuneLearnedWordContext : NSObject
@property (readonly, copy, nonatomic) NSString *before;
@property (readonly, copy, nonatomic) NSString *after;
- (instancetype)initWithBefore:(NSString *)before after:(NSString *)after NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// 個人學習詞彙及其前後搭配清單。
@interface AttuneLearnedWord : NSObject
@property (readonly, copy, nonatomic) NSString *word;
@property (readonly, copy, nonatomic) NSArray<AttuneLearnedWordContext *> *contexts;
- (instancetype)initWithWord:(NSString *)word
                    contexts:(NSArray<AttuneLearnedWordContext *> *)contexts NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface LanguageModelManager : NSObject

+ (void)loadDataModel:(InputMode)mode;
+ (void)loadUserPhrasesWithPlainBopomofoEnabled:(BOOL)userPhraseForPlainBopomofo NS_SWIFT_NAME(loadUserPhrases(enableForPlainBopomofo:));
+ (void)loadUserPhraseReplacement;
+ (void)setupDataModelValueConverter;
+ (BOOL)checkIfUserLanguageModelFilesExist;

+ (BOOL)checkIfUserPhraseExist:(NSString *)userPhrase key:(NSString *)key NS_SWIFT_NAME(checkIfExist(userPhrase:key:));
+ (BOOL)writeUserPhrase:(NSString *)userPhrase;
+ (BOOL)removeUserPhrase:(NSString *)userPhrase;

+ (nullable NSString *)readingFor:(NSString *)phrase;

/// 載入個人學習紀錄，並從此自動存回同一個檔案。未呼叫時學習結果只留在記憶體。
+ (void)startPersonalLearningWithPath:(NSString *)path NS_SWIFT_NAME(startPersonalLearning(path:));
/// 停止存檔，供測試還原。
+ (void)stopPersonalLearningStorage;
/// 依偏好設定決定選字時是否使用學習結果。
+ (void)syncPersonalLearningWithPreferences;
/// 立即寫入尚未存檔的學習結果。
+ (void)savePersonalLearning;
/// 刪除所有學習結果與檔案。
+ (BOOL)clearPersonalLearning;
@property (class, readonly, nonatomic) NSInteger learnedWordCount;
/// 學過的詞，常用的在前。
@property (class, readonly, nonatomic) NSArray<NSString *> *learnedWords;
/// 學過的詞與前後搭配，常用的在前。
@property (class, readonly, nonatomic) NSArray<AttuneLearnedWord *> *learnedWordEntries;

@property (class, readonly, nonatomic) NSString *dataFolderPath;
@property (class, readonly, nonatomic) NSString *userPhrasesDataPathAttune;
@property (class, readonly, nonatomic) NSString *userPhrasesDataPathPlainBopomofo;
@property (class, readonly, nonatomic) NSString *excludedPhrasesDataPathAttune;
@property (class, readonly, nonatomic) NSString *excludedPhrasesDataPathPlainBopomofo;
@property (class, readonly, nonatomic) NSString *phraseReplacementDataPathAttune;
@property (class, assign, nonatomic) BOOL phraseReplacementEnabled;

@end

/// The following methods are merely for testing.
@interface LanguageModelManager ()
+ (void)loadDataModels;
@end

@interface LanguageModelManager ()
+ (NSString *)annotateVariantForCharacters:(NSString *)characters readings:(NSString *)readings NS_SWIFT_NAME(annotateVariant(characters:readings:));
@end

NS_ASSUME_NONNULL_END
