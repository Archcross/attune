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

@class KeyHandlerInput;
@class InputState;

NS_ASSUME_NONNULL_BEGIN

typedef NSString *const InputMode NS_TYPED_ENUM;
extern InputMode InputModeBopomofo;
extern InputMode InputModePlainBopomofo;

@class KeyHandler;

@protocol KeyHandlerDelegate <NSObject>
- (id)candidateControllerForKeyHandler:(KeyHandler *)keyHandler;
- (void)keyHandler:(KeyHandler *)keyHandler didSelectCandidateAtIndex:(NSInteger)index candidateController:(id)controller;
- (BOOL)keyHandler:(KeyHandler *)keyHandler didRequestWriteUserPhraseWithState:(InputState *)state;
- (BOOL)keyHandler:(KeyHandler *)keyHandler didRequestBoostScoreForPhrase:(NSString *)phrase reading:(NSString *)reading;
- (BOOL)keyHandler:(KeyHandler *)keyHandler didRequestExcludePhrase:(NSString *)phrase reading:(NSString *)reading;
- (BOOL)keyHandlerDidRequestReloadLanguageModel:(KeyHandler *)keyHandler;
@end

@interface BuildAssociatedPhraseParams: NSObject
@property (strong, nonatomic) id previousState;
@property (assign, nonatomic) size_t prefixCursorIndex;
@property (strong, nonatomic) NSString *reading;
@property (strong, nonatomic) NSString *value;
@property (assign, nonatomic) NSInteger candidateIndex;
@property (assign, nonatomic) BOOL useVerticalMode;
@property (assign, nonatomic) BOOL autoTriggered;
@end

/// 組字區單一注音位置的目前狀態快照（供 AI 文字校正檢視用）。
@interface KeyHandlerGridPositionSnapshot : NSObject
@property (assign, nonatomic, readonly) NSInteger gridIndex;
@property (copy, nonatomic, readonly) NSString *reading;
@property (copy, nonatomic, readonly) NSString *currentValue;
@property (assign, nonatomic, readonly) BOOL isOverridden;
@property (assign, nonatomic, readonly) BOOL isUserPhrase;
@property (assign, nonatomic, readonly) NSInteger nodeStartIndex;
@property (assign, nonatomic, readonly) NSInteger nodeSpanningLength;
@property (copy, nonatomic, readonly) NSString *nodeReading;
@property (copy, nonatomic, readonly) NSString *nodeValue;
@property (assign, nonatomic, readonly) BOOL isSingleCodePointPerReading;
/// 使用者曾在同樣的前文選過這個詞。
@property (assign, nonatomic) BOOL isLearned;
@end

/// 一段依原始格線位置描述的替換。每組新讀音與文字對應一個詞庫節點。
@interface KeyHandlerAIReplacement : NSObject
@property (assign, nonatomic, readonly) NSInteger startIndex;
@property (copy, nonatomic, readonly) NSArray<NSString *> *originalReadings;
@property (copy, nonatomic, readonly) NSArray<NSString *> *originalValues;
@property (copy, nonatomic, readonly) NSArray<NSArray<NSString *> *> *replacementReadings;
@property (copy, nonatomic, readonly) NSArray<NSString *> *replacementValues;
- (instancetype)initWithStartIndex:(NSInteger)startIndex
                  originalReadings:(NSArray<NSString *> *)originalReadings
                    originalValues:(NSArray<NSString *> *)originalValues
               replacementReadings:(NSArray<NSArray<NSString *> *> *)replacementReadings
                 replacementValues:(NSArray<NSString *> *)replacementValues
    NS_SWIFT_NAME(init(startIndex:originalReadings:originalValues:replacementReadings:replacementValues:));
@end

@interface KeyHandler : NSObject

- (BOOL)handleInput:(KeyHandlerInput *)input
              state:(InputState *)state
      stateCallback:(void (^)(InputState *))stateCallback
      errorCallback:(void (^)(void))errorCallback NS_SWIFT_NAME(handle(input:state:stateCallback:errorCallback:));
- (BOOL)handleAssociatedPhraseWithState:(InputState *)state
                        useVerticalMode:(BOOL)useVerticalMode
                          stateCallback:(void (^)(InputState *))stateCallback
                          errorCallback:(void (^)(void))errorCallback
                            autoTriggered:(BOOL)useShiftKey
                      maxCandidateCount:(size_t)maxCandidateCount;

- (void)syncWithPreferences;
- (void)fixNodeWithReading:(NSString *)reading
                                 value:(NSString *)value
                   originalCursorIndex:(size_t)originalCursorIndex
    useMoveCursorAfterSelectionSetting:(BOOL)flag NS_SWIFT_NAME(fixNode(reading:value:originalCursorIndex:useMoveCursorAfterSelectionSetting:));
- (void)fixNodeForAssociatedPhraseWithPrefixAt:(size_t)prefixCursorIndex
                                 prefixReading:(NSString *)pfxReading
                                   prefixValue:(NSString *)pfxValue
                       associatedPhraseReading:(NSString *)phraseReading
                         associatedPhraseValue:(NSString *)phraseValue;
- (void)clear;

- (void)handleForceCommitWithStateCallback:(void (^)(InputState *))stateCallback
    NS_SWIFT_NAME(handleForceCommit(stateCallback:));

- (InputState *)buildInputtingState;

- (nullable InputState *)buildAssociatedPhrasePlainStateWithReading:(NSString *)reading
                                                              value:(NSString *)value
                                                    useVerticalMode:(BOOL)useVerticalMode;
- (nullable InputState *)buildAssociatedPhraseStateWithParams:(BuildAssociatedPhraseParams *)params;

- (size_t)computeActualCursorIndex:(size_t)cursor;

- (NSArray<NSString *> *)collectUserFileIssues;

/// 取得目前組字區每個注音位置的快照列表。
- (NSArray<KeyHandlerGridPositionSnapshot *> *)gridPositionSnapshots;

/// 查詢指定注音在詞庫中的所有合法候選字（已去除重複項目）。
- (NSArray<NSString *> *)validCandidateValuesForReading:(NSString *)reading;

/// 查詢並正向驗證指定文字的候選讀音，優先採用原始讀音。
- (NSArray<NSArray<NSString *> *> *)aiCandidateReadingsForValue:(NSString *)value
                                         originalReadings:(NSArray<NSString *> *)originalReadings;

/// 以目前的注音配置判斷是否能提供大千鍵位。
- (nullable NSString *)aiStandardKeysForReading:(NSString *)reading;

/// 以詞庫列出與原讀音相同或相近的整句，依常用度由高到低排列。
/// `similarReadings` 與 `readings` 等長，列出每個位置可能誤按的讀音；空字串讀音的位置沿用 `values` 原文。
- (NSArray<NSString *> *)aiSentenceCandidatesForReadings:(NSArray<NSString *> *)readings
                                                  values:(NSArray<NSString *> *)values
                                         similarReadings:(NSArray<NSArray<NSString *> *> *)similarReadings
                                                   limit:(NSInteger)limit
    NS_SWIFT_NAME(aiSentenceCandidates(readings:values:similarReadings:limit:));

/// 先在獨立格線驗證整段組字。預覽時保留目前格線與游標。
- (BOOL)applyAIReplacements:(NSArray<KeyHandlerAIReplacement *> *)replacements
                previewOnly:(BOOL)previewOnly NS_SWIFT_NAME(applyAIReplacements(_:previewOnly:));

/// 使用者採納了最近一次套用的 AI 修改，視同親自選字。
- (void)confirmAppliedAIReplacements;

/// 從送出的文字學習使用者選過的詞。文字與組字區內容不符時不學。
- (void)learnFromCommittedText:(NSString *)text NS_SWIFT_NAME(learn(fromCommittedText:));

@property (strong, nonatomic) InputMode inputMode;
@property (weak, nonatomic) id<KeyHandlerDelegate> delegate;
@property (assign, nonatomic, readonly) NSInteger actualCandidateCursorIndex;
@property (assign, nonatomic, readonly) NSInteger cursorIndex;
@property (assign, nonatomic, readonly) BOOL isReadingBufferEmpty;
@end

NS_ASSUME_NONNULL_END
