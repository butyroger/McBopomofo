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

#import "KeyHandler.h"
#import "LanguageModelManager+Privates.h"
#import "Mandarin.h"
#import "McBopomofo-Swift.h"
#import "McBopomofoLM.h"
#import "UTF8Helper.h"
#import "UserOverrideModel.h"
#import "reading_grid.h"

#import <algorithm>
#import <optional>
#import <sstream>
#import <string>
#import <unordered_map>
#import <utility>
#import <vector>

@import CandidateUI;
@import NSStringUtils;
@import OpenCCBridge;
@import ChineseNumbers;
@import RomanNumbers;
@import BopomofoBraille;

InputMode InputModeBopomofo = @"org.openvanilla.inputmethod.McBopomofo.Bopomofo";
InputMode InputModePlainBopomofo = @"org.openvanilla.inputmethod.McBopomofo.PlainBopomofo";

// MARK: - Mixed Chinese and English

static const char kAutoSpaceReading[] = "_literal_ ";

/// A letter put by the smart English mode, or an English word picked from the
/// completions.
static bool IsEnglishReading(const std::string &reading)
{
    const std::string literal = McBopomofo::McBopomofoLM::kLiteralKeyPrefix;
    if (reading.rfind(McBopomofo::McBopomofoLM::kEnglishKeyPrefix, 0) == 0) {
        return true;
    }
    return reading.size() == literal.size() + 1 && reading.rfind(literal, 0) == 0 && isalpha((unsigned char)reading.back());
}

/// An English letter or word, or a half-width digit.
static bool IsHalfWidthAlphanumericReading(const std::string &reading)
{
    if (IsEnglishReading(reading)) {
        return true;
    }
    const std::string literal = McBopomofo::McBopomofoLM::kLiteralKeyPrefix;
    const std::string numpad = "_numpad_";
    if ((reading.size() == literal.size() + 1 && reading.rfind(literal, 0) == 0)
        || (reading.size() == numpad.size() + 1 && reading.rfind(numpad, 0) == 0)) {
        return isdigit((unsigned char)reading.back());
    }
    return false;
}

/// A Bopomofo syllable, which gives a Chinese character. Punctuation, digits
/// and other special readings start with "_".
static bool IsChineseReading(const std::string &reading)
{
    // A Chinese character put as is, such as from a common sentence.
    const std::string literal = McBopomofo::McBopomofoLM::kLiteralKeyPrefix;
    if (reading.size() == literal.size() + 3 && reading.rfind(literal, 0) == 0) {
        unsigned char lead = (unsigned char)reading[literal.size()];
        return lead >= 0xE3 && lead <= 0xE9;
    }
    return !reading.empty() && reading[0] != '_' && reading != " ";
}

@implementation KeyHandler {
    std::shared_ptr<Formosa::Gramambular2::LanguageModel> _emptySharedPtr;

    // the reading buffer that takes user input
    Formosa::Mandarin::BopomofoReadingBuffer *_bpmfReadingBuffer;

    // language model
    McBopomofo::McBopomofoLM *_languageModel;

    // user override model
    McBopomofo::UserOverrideModel *_userOverrideModel;

    Formosa::Gramambular2::ReadingGrid *_grid;
    Formosa::Gramambular2::ReadingGrid::WalkResult _latestWalk;

    NSString *_inputMode;

    // The punctuation reading replaced by the symbol table, to be restored
    // when the user cancels.
    std::string _readingBeforeSymbolTable;

    // The keys typed for the Bopomofo reading being composed, so that they
    // can be turned into English as typed.
    std::string _rawKeysOfReading;

    // Smart Chinese/English switching: English letters typed are put into
    // the composing buffer as is, until a space, a symbol or Backspace.
    BOOL _smartEnglishMode;
    BOOL _smartEnglishDigitsOnly;

    // Whether the last key handled was Esc that trimmed the composing buffer,
    // so that another Esc right after it clears everything.
    BOOL _lastKeyWasTrimmingEsc;

    // Whether the last key was a digit passed to the app as is, such as "1"
    // typed with nothing composed, and whether the key being handled comes
    // right after it, so that "1." and "1、2" are typed as numbered lists.
    BOOL _lastKeyWasPassedDigit;
    BOOL _afterPassedDigit;

    // Phrases picked in this composition, as "value reading", which have
    // just become temporary phrases and are not typed again yet.
    NSMutableSet<NSString *> *_phrasesPickedInComposition;

    // The rest of a common sentence suggested by the last inputting state
    // built, to be taken with Tab.
    NSString *_sentenceCompletion;
}

@synthesize delegate = _delegate;

- (NSString *)inputMode
{
    return _inputMode;
}

- (void)setInputMode:(NSString *)value
{
    NSString *newInputMode;
    McBopomofo::McBopomofoLM *newLanguageModel;

    if ([value isKindOfClass:[NSString class]] && [value isEqual:InputModePlainBopomofo]) {
        newInputMode = InputModePlainBopomofo;
        newLanguageModel = [LanguageModelManager languageModelPlainBopomofo];
        newLanguageModel->setPhraseReplacementEnabled(false);
    } else {
        newInputMode = InputModeBopomofo;
        newLanguageModel = [LanguageModelManager languageModelMcBopomofo];
        newLanguageModel->setPhraseReplacementEnabled(Preferences.phraseReplacementEnabled);
    }
    newLanguageModel->setExternalConverterEnabled(Preferences.chineseConversionStyle == ChineseConversionStyleModel);

    // Only apply the changes if the value is changed
    if (![_inputMode isEqualToString:newInputMode]) {
        _inputMode = newInputMode;
        _languageModel = newLanguageModel;

        if (_grid == nullptr) {
            NSLog(@"warning: _grid used after release");
        }

        if (_grid != nullptr) {
            delete _grid;
            // This returns a shared_ptr that in turn points to an unmanaged object.
            std::shared_ptr<Formosa::Gramambular2::LanguageModel> lm(_emptySharedPtr, _languageModel);
            _grid = new Formosa::Gramambular2::ReadingGrid(lm);
            _grid->setReadingSeparator("-");
        }

        if (!_bpmfReadingBuffer->isEmpty()) {
            _bpmfReadingBuffer->clear();
        }
    }
}

- (void)dealloc
{
    delete _bpmfReadingBuffer;
    delete _grid;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _bpmfReadingBuffer = new Formosa::Mandarin::BopomofoReadingBuffer(Formosa::Mandarin::BopomofoKeyboardLayout::StandardLayout());

        // create the lattice builder
        _languageModel = [LanguageModelManager languageModelMcBopomofo];
        _languageModel->setPhraseReplacementEnabled(Preferences.phraseReplacementEnabled);
        _userOverrideModel = [LanguageModelManager userOverrideModel];

        // This returns a shared_ptr that in turn points to an unmanaged object.
        std::shared_ptr<Formosa::Gramambular2::LanguageModel> lm(_emptySharedPtr, _languageModel);
        _grid = new Formosa::Gramambular2::ReadingGrid(lm);
        _grid->setReadingSeparator("-");

        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            [LanguageModelManager languageModelMcBopomofo]->setEnglishCompletionProvider([](const std::string &word) {
                std::vector<std::string> completions;
                for (NSString *completion in [EnglishWords completionsFor:@(word.c_str())]) {
                    completions.push_back(completion.UTF8String);
                }
                return completions;
            });
        });

        _inputMode = InputModeBopomofo;
    }
    return self;
}

- (void)syncWithPreferences
{
    KeyboardLayout layout = Preferences.keyboardLayout;
    switch (layout) {
    case KeyboardLayoutStandard:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::StandardLayout());
        break;
    case KeyboardLayoutEten:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::ETenLayout());
        break;
    case KeyboardLayoutHsu:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::HsuLayout());
        break;
    case KeyboardLayoutEten26:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::ETen26Layout());
        break;
    case KeyboardLayoutHanyuPinyin:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::HanyuPinyinLayout());
        break;
    case KeyboardLayoutIBM:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::IBMLayout());
        break;
    default:
        _bpmfReadingBuffer->setKeyboardLayout(Formosa::Mandarin::BopomofoKeyboardLayout::StandardLayout());
        Preferences.keyboardLayout = KeyboardLayoutStandard;
    }
    _languageModel->setExternalConverterEnabled(Preferences.chineseConversionStyle == ChineseConversionStyleModel);
}

- (void)fixNodeWithReading:(NSString *)reading value:(NSString *)value originalCursorIndex:(size_t)originalCursorIndex useMoveCursorAfterSelectionSetting:(BOOL)flag
{
    // Since WalkResult makes references to the current nodes, we must make a
    // copy of the walk that *has a copy* of the current nodes to capture the
    // current state. ReadingGrid::overrideCandidate() changes the state, and
    // so having a simple copy of latestWalk_ (auto prevWalk = _latestWalk;)
    // is NOT enough.
    Formosa::Gramambular2::ReadingGrid::WalkResult prevWalk = _latestWalk.copyWithFixedNodes();

    size_t actualCursor = self.actualCandidateCursorIndex;
    Formosa::Gramambular2::ReadingGrid::Candidate candidate(reading.UTF8String, value.UTF8String);
    if (!_grid->overrideCandidate(actualCursor, candidate)) {
        return;
    }

    [self _walk];

    // Update the user override model if warranted.
    size_t accumulatedCursor = 0;
    auto nodeIter = _latestWalk.findNodeAt(actualCursor, &accumulatedCursor);
    if (nodeIter == _latestWalk.nodes.cend()) {
        return;
    }
    Formosa::Gramambular2::ReadingGrid::NodePtr currentNode = *nodeIter;
    if (currentNode != nullptr && currentNode->currentUnigram().score() > -8) {
        [LanguageModelManager observeUserOverrideWithWalkBefore:prevWalk walkAfter:_latestWalk cursor:self.actualCandidateCursorIndex];
        [self _learnPhraseIfFrequentlyChosen:currentNode];
        [self _learnBrokenUpPhraseIfFrequentlyChosen:currentNode walkBefore:prevWalk cursor:actualCursor];
    }

    if (currentNode != nullptr && flag && Preferences.moveCursorAfterSelectingCandidate) {
        _grid->setCursor(accumulatedCursor);
    } else {
        _grid->setCursor(originalCursorIndex);
    }
}

// Inserts a reading whose candidates are symbols at the cursor, and lets the
// user pick one from the grid of the symbol table.
- (BOOL)_enterSymbolTableWithKey:(const std::string &)key input:(KeyHandlerInput *)input stateCallback:(void (^)(InputState *))stateCallback
{
    if (!_languageModel->hasUnigrams(key)) {
        return NO;
    }
    _readingBeforeSymbolTable.clear();
    _grid->insertReading(key);
    [self _walk];
    size_t originalCursorIndex = _grid->cursor();
    if (Preferences.selectPhraseAfterCursorAsCandidate) {
        _grid->setCursor(originalCursorIndex - 1);
    }
    InputStateChoosingCandidate *choosingCandidate = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:input.useVerticalMode];
    InputChoosingPunctuationList *choosingPunctuationList = [[InputChoosingPunctuationList alloc] initWithChoosingCandidate:choosingCandidate];
    choosingPunctuationList.originalCursorIndex = originalCursorIndex;
    stateCallback(choosingPunctuationList);
    return YES;
}

// If the candidate cursor is at a punctuation, replaces it with the symbol
// table, with the symbols of the same key first.
- (BOOL)_expandPunctuationToSymbolTableWithInput:(KeyHandlerInput *)input stateCallback:(void (^)(InputState *))stateCallback
{
    size_t endCursor = 0;
    auto nodeIter = _latestWalk.findNodeAt(self.actualCandidateCursorIndex, &endCursor);
    if (nodeIter == _latestWalk.nodes.cend()) {
        return NO;
    }
    std::string reading = (*nodeIter)->reading();
    if ((*nodeIter)->spanningLength() != 1 || reading.rfind("_", 0) != 0 ||
        reading.find("punctuation_") == std::string::npos ||
        reading.rfind(McBopomofo::McBopomofoLM::kSymbolsKeyPrefix, 0) == 0 ||
        reading.rfind(McBopomofo::McBopomofoLM::kPunctuationListKey, 0) == 0) {
        return NO;
    }
    std::string key = std::string(McBopomofo::McBopomofoLM::kSymbolsKeyPrefix) + reading;
    if (!_languageModel->hasUnigrams(key)) {
        return NO;
    }

    _grid->setCursor(endCursor);
    _grid->deleteReadingBeforeCursor();
    [self _walk];
    if (![self _enterSymbolTableWithKey:key input:input stateCallback:stateCallback]) {
        return NO;
    }
    _readingBeforeSymbolTable = reading;
    return YES;
}

- (BOOL)_handleTextTemplateState:(InputState *)state
                           input:(KeyHandlerInput *)input
                   stateCallback:(void (^)(InputState *))stateCallback
                   errorCallback:(void (^)(void))errorCallback
{
    InputStateTextTemplate *templateState = (InputStateTextTemplate *)state;
    UniChar charCode = input.charCode;
    if (charCode == 27) {
        stateCallback([[InputStateEmpty alloc] init]);
        return YES;
    }
    if ((charCode == 8) || input.isDelete) {
        NSString *code = templateState.code;
        if (code.length == 0) {
            stateCallback([[InputStateEmpty alloc] init]);
            return YES;
        }
        stateCallback([[InputStateTextTemplate alloc] initWithCode:[code substringToIndex:code.length - 1]]);
        return YES;
    }
    // Pressing ` again switches to the symbol table.
    if ((char)charCode == '`') {
        [self clear];
        if (![self _enterSymbolTableWithKey:std::string(McBopomofo::McBopomofoLM::kSymbolsKeyPrefix) input:input stateCallback:stateCallback]) {
            errorCallback();
        }
        return YES;
    }
    // Shift + a candidate key selects the candidate, except for the operators
    // of a number, such as * for Shift + 8.
    BOOL isNumberOperator = [QuickNumbers isNumberCode:templateState.code] && charCode < 0x80 && strchr("*()+:", (char)charCode) && charCode != 0;
    if (input.isShiftHold && !isNumberOperator) {
        VTCandidateController *gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
        for (VTCandidateKeyLabel *label in gCurrentCandidateController.keyLabels) {
            if ([input.inputTextIgnoringModifiers compare:label.key options:NSCaseInsensitiveSearch] == NSOrderedSame) {
                return NO;
            }
        }
    }
    if (charCode < 128 && isprint(charCode) && charCode != ' ') {
        if (templateState.code.length > 50) {
            errorCallback();
            return YES;
        }
        NSString *appended = [NSString stringWithFormat:@"%@%c", templateState.code, charCode];
        stateCallback([[InputStateTextTemplate alloc] initWithCode:appended]);
        return YES;
    }
    return NO;
}

- (void)_addTemporaryPhrase:(NSString *)phrase
{
    if (_phrasesPickedInComposition == nil) {
        _phrasesPickedInComposition = [NSMutableSet set];
    }
    [_phrasesPickedInComposition addObject:phrase];
    [LanguageModelManager addTemporaryPhrase:phrase];
}

// Called before the composing buffer is committed. A temporary phrase typed
// again, not just picked in this composition, becomes a user phrase. English
// words typed are remembered for the completions.
- (void)_learnFromCommittedComposition
{
    if (_inputMode != InputModeBopomofo) {
        return;
    }
    NSMutableArray<NSString *> *englishWords = [NSMutableArray array];
    NSMutableString *word = [NSMutableString string];
    for (const auto &node : _latestWalk.nodes) {
        const std::string &reading = node->reading();
        NSString *value = @(node->currentUnigram().value().c_str());
        BOOL isLetter = value.length == 1 && [[NSCharacterSet letterCharacterSet] characterIsMember:[value characterAtIndex:0]] && [value characterAtIndex:0] < 0x80;
        if (reading.rfind(McBopomofo::McBopomofoLM::kLiteralKeyPrefix, 0) == 0 && isLetter) {
            [word appendString:value];
            continue;
        }
        if (reading.rfind(McBopomofo::McBopomofoLM::kEnglishKeyPrefix, 0) == 0) {
            [word appendString:value];
            continue;
        }
        if (word.length) {
            [englishWords addObject:[word copy]];
            [word setString:@""];
        }
        if (node->spanningLength() < 2 || reading.empty() || reading[0] == '_') {
            continue;
        }
        NSString *phrase = [NSString stringWithFormat:@"%@ %@", value, @(reading.c_str())];
        if ([_phrasesPickedInComposition containsObject:phrase] || ![LanguageModelManager isTemporaryPhrase:phrase]) {
            continue;
        }
        [LanguageModelManager removeTemporaryPhrase:phrase];
        if ([LanguageModelManager learnUserPhrase:phrase] && [self.delegate respondsToSelector:@selector(keyHandler:didLearnPhrase:reading:)]) {
            [self.delegate keyHandler:self didLearnPhrase:value reading:@(reading.c_str())];
        }
    }
    if (word.length) {
        [englishWords addObject:[word copy]];
    }
    if (englishWords.count) {
        [EnglishWords record:englishWords];
    }

    NSMutableString *committed = [NSMutableString string];
    for (const auto &node : _latestWalk.nodes) {
        [committed appendString:@(node->value().c_str())];
    }
    [CommonSentences record:committed];
}

// Turns a multi-character phrase into a user phrase once the user has picked
// it this many times, so that it wins without any context from then on.
static const size_t kLearnPhraseThreshold = 2;

- (void)_learnPhraseIfFrequentlyChosen:(const Formosa::Gramambular2::ReadingGrid::NodePtr &)node
{
    if (_inputMode != InputModeBopomofo || node->spanningLength() < 2) {
        return;
    }

    const auto &unigram = node->currentUnigram();
    // Skip expanded input macros, and values that the user phrase file
    // format cannot hold.
    if (!unigram.rawValue().empty() && unigram.rawValue() != unigram.value()) {
        return;
    }
    NSString *value = @(unigram.value().c_str());
    NSString *reading = @(node->reading().c_str());
    if (value.length == 0 || [value rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound) {
        return;
    }
    if ([reading hasPrefix:@"_"] || [reading containsString:@"-"] == NO) {
        return;
    }

    NSString *phrase = [NSString stringWithFormat:@"%@ %@", value, reading];
    if (_userOverrideModel->candidateObservationCount(unigram.value()) < kLearnPhraseThreshold) {
        [self _addTemporaryPhrase:phrase];
        return;
    }

    [LanguageModelManager removeTemporaryPhrase:phrase];
    if (![LanguageModelManager learnUserPhrase:phrase]) {
        return;
    }
    if ([self.delegate respondsToSelector:@selector(keyHandler:didLearnPhrase:reading:)]) {
        [self.delegate keyHandler:self didLearnPhrase:value reading:reading];
    }
}

// When the user picks a single character inside a phrase, such as 氏 in 許是,
// the user override model can never suggest it again, since the next walk
// gives the phrase 許是 again and not the characters it observed. So once the
// same character has been picked this many times, learn the characters that
// now take the place of the phrase, such as 許氏, as a user phrase.
- (void)_learnBrokenUpPhraseIfFrequentlyChosen:(const Formosa::Gramambular2::ReadingGrid::NodePtr &)node walkBefore:(const Formosa::Gramambular2::ReadingGrid::WalkResult &)walkBefore cursor:(size_t)cursor
{
    if (_inputMode != InputModeBopomofo || node->spanningLength() != 1) {
        return;
    }

    size_t phraseEnd = 0;
    auto prevNodeIter = walkBefore.findNodeAt(cursor, &phraseEnd);
    if (prevNodeIter == walkBefore.nodes.cend()) {
        return;
    }
    size_t phraseLength = (*prevNodeIter)->spanningLength();
    if (phraseLength < 2 || phraseLength > 4) {
        return;
    }
    size_t phraseStart = phraseEnd - phraseLength;

    // Collect the nodes that now cover the span of the old phrase.
    NSMutableString *value = [NSMutableString string];
    NSMutableArray<NSString *> *readings = [NSMutableArray array];
    size_t position = 0;
    for (const auto &n : _latestWalk.nodes) {
        size_t start = position;
        position += n->spanningLength();
        if (position <= phraseStart) {
            continue;
        }
        if (start >= phraseEnd) {
            break;
        }
        if (start < phraseStart || position > phraseEnd) {
            return;
        }
        const auto &unigram = n->currentUnigram();
        if (n->reading().empty() || n->reading()[0] == '_' || (!unigram.rawValue().empty() && unigram.rawValue() != unigram.value())) {
            return;
        }
        [value appendString:@(unigram.value().c_str())];
        [readings addObject:@(n->reading().c_str())];
    }
    if (value.length == 0 || [value rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound) {
        return;
    }

    NSString *reading = [readings componentsJoinedByString:@"-"];
    NSString *phrase = [NSString stringWithFormat:@"%@ %@", value, reading];
    if (_userOverrideModel->observationCount(_latestWalk, cursor, node->currentUnigram().value()) < kLearnPhraseThreshold) {
        [self _addTemporaryPhrase:phrase];
        return;
    }

    [LanguageModelManager removeTemporaryPhrase:phrase];
    if (![LanguageModelManager learnUserPhrase:phrase]) {
        return;
    }
    if ([self.delegate respondsToSelector:@selector(keyHandler:didLearnPhrase:reading:)]) {
        [self.delegate keyHandler:self didLearnPhrase:value reading:reading];
    }
}

- (void)fixNodeForAssociatedPhraseWithPrefixAt:(size_t)prefixCursorIndex prefixReading:(NSString *)pfxReading prefixValue:(NSString *)pfxValue associatedPhraseReading:(NSString *)phraseReading associatedPhraseValue:(NSString *)phraseValue
{

    if (_grid->length() == 0) {
        return;
    }

    // Unlike actualCandidateCursorIndex() which takes the Hanyin/MS IME cursor
    // modes into consideration, prefixCursorIndex is *already* the actual node
    // position in the grid. The only boundary condition is when prefixCursorIndex
    // is at the end. That's when we should decrement by one.
    size_t actualPrefixCursorIndex = (prefixCursorIndex == _grid->length())
        ? prefixCursorIndex - 1
        : prefixCursorIndex;
    // First of all, let's find the target node where the prefix is found. The
    // node may not be exactly the same as the prefix.
    size_t accumulatedCursor = 0;
    auto nodeIter = _latestWalk.findNodeAt(actualPrefixCursorIndex, &accumulatedCursor);

    // Should not happen. The end location must be >= the node's spanning length.
    if (accumulatedCursor < (*nodeIter)->spanningLength()) {
        return;
    }

    // Let's do a split override. If a node is now ABCD, let's make four overrides
    // A-B-C-D, essentially splitting the node. Why? Because we're inserting an
    // associated phrase. Say the phrase is BCEF with the prefix BC. If we don't
    // do the override, the nodes that represent A and D may not carry the same
    // values after the next walk, since the underlying reading is now a-bcef-d
    // and that does not necessary guarantee that A and D will be there.
    std::vector<std::string> originalNodeValues = McBopomofo::Split((*nodeIter)->value());
    if (originalNodeValues.size() == (*nodeIter)->spanningLength()) {
        // Only performs this if the condition is satisfied.
        size_t overrideIndex = accumulatedCursor - (*nodeIter)->spanningLength();
        for (const auto& value : originalNodeValues) {
            _grid->overrideCandidate(overrideIndex, value);
            ++overrideIndex;
        }
    }

    std::string prefixReading(pfxReading.UTF8String);
    std::string prefixValue(pfxValue.UTF8String);

    // Now, we override the prefix candidate again. This provides us with
    // information for how many more we need to fill in to complete the
    // associated phrase.
    Formosa::Gramambular2::ReadingGrid::Candidate prefixCandidate { prefixReading,
        prefixValue };
    if (!_grid->overrideCandidate(actualPrefixCursorIndex, prefixCandidate)) {
        return;
    }
    [self _walk];

    // Now we've set ourselves up. Because associated phrases require the strict
    // one-reading-for-one-value rule, we can comfortably count how many readings
    // we'll need to insert. First, let's move to the end of the newly overridden
    // phrase.
    nodeIter = _latestWalk.findNodeAt(actualPrefixCursorIndex, &accumulatedCursor);
    _grid->setCursor(accumulatedCursor);

    std::string associatedPhraseReading(phraseReading.UTF8String);
    std::string associatedPhraseValue(phraseValue.UTF8String);
    std::vector<std::string> associatedPhraseValues = McBopomofo::Split(associatedPhraseValue);

    // Compute how many more reading do we have to insert.
    size_t nodeSpanningLength = (*nodeIter)->spanningLength();
    std::vector<std::string> splitReadings = McBopomofo::AssociatedPhrasesV2::SplitReadings(associatedPhraseReading);
    size_t splitReadingsSize = splitReadings.size();
    if (nodeSpanningLength >= splitReadingsSize) {
        // Shouldn't happen
        return;
    }

    for (size_t i = nodeSpanningLength; i < splitReadingsSize; i++) {
        _grid->insertReading(splitReadings[i]);
        ++accumulatedCursor;
        if (i < associatedPhraseValues.size()) {
            _grid->overrideCandidate(accumulatedCursor, associatedPhraseValues[i]);
        }
        _grid->setCursor(accumulatedCursor);
    }

    // Finally, let's override with the full associated phrase's value.
    if (!_grid->overrideCandidate(actualPrefixCursorIndex,
            associatedPhraseValue)) {
        // Shouldn't happen
    }

    [self _walk];
    // Cursor is already at accumulatedCursor, so no more work here.
}

- (BOOL)_isSmartSwitchingAvailableForInput:(KeyHandlerInput *)input
{
    return Preferences.smartChineseEnglishSwitchEnabled && _inputMode == InputModeBopomofo
        && Preferences.keyboardLayout != KeyboardLayoutHanyuPinyin
        && !input.isControlHold && !input.isCommandHold && !input.isOptionHold && !input.isNumericPad;
}

- (void)_setSmartEnglishMode:(BOOL)englishMode
{
    if (_smartEnglishMode == englishMode) {
        return;
    }
    _smartEnglishMode = englishMode;
    [ModeStatusBar.shared setSmartEnglishMode:englishMode];
}

- (int)_componentCount:(const Formosa::Mandarin::BopomofoSyllable &)syllable
{
    return (syllable.hasConsonant() ? 1 : 0) + (syllable.hasMiddleVowel() ? 1 : 0) + (syllable.hasVowel() ? 1 : 0);
}

/// The keys typed for the current reading. If they are out of sync with the
/// reading, such as after Backspace, gives the keys that make the reading.
- (std::string)_rawKeysOfCurrentReading
{
    if (_bpmfReadingBuffer->isEmpty()) {
        return "";
    }
    Formosa::Mandarin::BopomofoReadingBuffer tmpBuffer(_bpmfReadingBuffer->keyboardLayout());
    for (char k : _rawKeysOfReading) {
        tmpBuffer.combineKey(k);
    }
    if (tmpBuffer.composedString() == _bpmfReadingBuffer->composedString()) {
        return _rawKeysOfReading;
    }
    return _bpmfReadingBuffer->keyboardLayout()->keySequenceFromSyllable(_bpmfReadingBuffer->syllable());
}

/// Puts the text into the composing buffer as is, one reading for each
/// character.
- (void)_insertLiteralText:(NSString *)text
{
    __block BOOL inserted = NO;
    if (text.length && [text characterAtIndex:0] < 0x80 && isalpha([text characterAtIndex:0])) {
        inserted = [self _insertAutoSpaceIfNeededBeforeEnglish:YES];
    }
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences usingBlock:^(NSString *substring, NSRange substringRange, NSRange enclosingRange, BOOL *stop) {
        std::string reading = std::string(McBopomofo::McBopomofoLM::kLiteralKeyPrefix) + substring.UTF8String;
        inserted = self->_grid->insertReading(reading) || inserted;
    }];
    if (inserted) {
        [self _walk];
    }
}

/// Puts a space between Chinese and English, like "你好 hello": before an
/// English letter typed after Chinese, or before Chinese typed after English.
- (BOOL)_insertAutoSpaceIfNeededBeforeEnglish:(BOOL)beforeEnglish
{
    if (!Preferences.autoSpaceBetweenChineseAndEnglish || _inputMode != InputModeBopomofo) {
        return NO;
    }
    size_t cursor = _grid->cursor();
    if (cursor == 0) {
        return NO;
    }
    const std::string &previous = _grid->readings()[cursor - 1];
    BOOL needed = beforeEnglish ? IsChineseReading(previous) : IsEnglishReading(previous);
    if (!needed) {
        return NO;
    }
    return _grid->insertReading(kAutoSpaceReading);
}

/// After deleting English with Backspace, also deletes the space put between
/// it and the Chinese before, unless there is still English after the cursor.
- (void)_removeAutoSpaceAfterDeletingEnglish
{
    size_t cursor = _grid->cursor();
    const auto &readings = _grid->readings();
    if (!Preferences.autoSpaceBetweenChineseAndEnglish || cursor < 2 || readings[cursor - 1] != kAutoSpaceReading || !IsChineseReading(readings[cursor - 2])) {
        return;
    }
    if (cursor < readings.size() && IsEnglishReading(readings[cursor])) {
        return;
    }
    _grid->deleteReadingBeforeCursor();
}

/// Fixes the case of the English word before the cursor, like "iphone" to
/// "iPhone", with the words the user has typed and some well-known ones.
- (void)_fixCaseOfEnglishWordBeforeCursor
{
    if (!Preferences.fixEnglishWordCase) {
        return;
    }
    const std::string prefix = McBopomofo::McBopomofoLM::kLiteralKeyPrefix;
    const auto &readings = _grid->readings();
    size_t cursor = _grid->cursor();
    size_t start = cursor;
    while (start > 0) {
        const std::string &reading = readings[start - 1];
        if (reading.size() != prefix.size() + 1 || reading.rfind(prefix, 0) != 0 || !isalpha((unsigned char)reading.back())) {
            break;
        }
        start--;
    }
    if (cursor - start < 2) {
        return;
    }
    std::string word;
    for (size_t i = start; i < cursor; i++) {
        word += readings[i].back();
    }
    NSString *fixed = [EnglishWords preferredCaseFor:[NSString stringWithUTF8String:word.c_str()]];
    if (fixed == nil || fixed.length != word.size() || [fixed isEqualToString:[NSString stringWithUTF8String:word.c_str()]]) {
        return;
    }
    for (size_t i = start; i < cursor; i++) {
        _grid->deleteReadingBeforeCursor();
    }
    [self _insertLiteralText:fixed];
}

/// Whether the key types a half-width punctuation because the cursor is right
/// after an English letter or a half-width digit, like "hello," and "3.5".
/// The key for 、 after a digit still types 、, like "1、2、3".
- (BOOL)_typesHalfWidthPunctuationAfterAlphanumeric:(UniChar)charCode
{
    if (!Preferences.halfWidthPunctuationAfterEnglish || _inputMode != InputModeBopomofo || !_bpmfReadingBuffer->isEmpty()) {
        return NO;
    }
    size_t cursor = _grid->cursor();
    BOOL afterDigit = NO;
    if (cursor > 0) {
        const std::string &reading = _grid->readings()[cursor - 1];
        if (!IsHalfWidthAlphanumericReading(reading)) {
            return NO;
        }
        afterDigit = !IsEnglishReading(reading);
    } else {
        // A digit just passed to the app, like the "1" of "1." at the start.
        afterDigit = _afterPassedDigit;
        if (!afterDigit) {
            return NO;
        }
    }
    return !(afterDigit && charCode == '\'');
}

/// After "=" is typed at the end of an arithmetic expression, such as
/// （2＋3）＊3＝, puts the result after it.
- (void)_appendArithmeticResultAfterKey:(UniChar)charCode stateCallback:(void (^)(InputState *))stateCallback
{
    if (charCode != '=' || _inputMode != InputModeBopomofo || !_bpmfReadingBuffer->isEmpty()) {
        return;
    }
    InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
    NSString *buffer = inputting.composingBuffer;
    NSUInteger cursor = MIN(inputting.cursorIndex, buffer.length);
    if (cursor == 0) {
        return;
    }
    // The text before the "=" just typed.
    NSString *expression = [buffer substringToIndex:cursor - 1];
    NSString *result = [QuickNumbers arithmeticResultEndingWith:expression];
    if (result == nil) {
        return;
    }
    [self _insertLiteralText:result];
    stateCallback([self buildInputtingState]);
}

/// Replaces the English letters before the cursor with one reading whose
/// candidates are the completions of the word, and lets the user pick one.
- (BOOL)_enterEnglishCompletionWithInput:(KeyHandlerInput *)input stateCallback:(void (^)(InputState *))stateCallback
{
    const std::string prefix = McBopomofo::McBopomofoLM::kLiteralKeyPrefix;
    const auto &readings = _grid->readings();
    size_t cursor = _grid->cursor();
    size_t start = cursor;
    while (start > 0) {
        const std::string &reading = readings[start - 1];
        if (reading.size() != prefix.size() + 1 || reading.rfind(prefix, 0) != 0 || !isalpha((unsigned char)reading.back())) {
            break;
        }
        start--;
    }
    if (cursor - start < 2) {
        return NO;
    }
    std::string word;
    for (size_t i = start; i < cursor; i++) {
        word += readings[i].back();
    }
    std::string key = std::string(McBopomofo::McBopomofoLM::kEnglishKeyPrefix) + word;
    if (_languageModel->getUnigrams(key).size() < 2) {
        return NO;
    }
    for (size_t i = start; i < cursor; i++) {
        _grid->deleteReadingBeforeCursor();
    }
    _grid->insertReading(key);
    [self _walk];
    size_t originalCursorIndex = _grid->cursor();
    if (Preferences.selectPhraseAfterCursorAsCandidate) {
        _grid->setCursor(originalCursorIndex - 1);
    }
    InputStateChoosingCandidate *choosingCandidate = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:input.useVerticalMode];
    choosingCandidate.originalCursorIndex = originalCursorIndex;
    stateCallback(choosingCandidate);
    return YES;
}

/// In the English mode, when the key ends a Bopomofo syllable typed right
/// after an English word, like "hello" and then ㄏㄠˇ ("hwf" in Hsu), turns
/// the keys of the syllable back into Chinese, so that Chinese can follow
/// English without a space. The key is a tone key, or a space for the first
/// tone. Nothing is changed if the letters may still be an English word.
- (BOOL)_convertTrailingEnglishToChineseWithKey:(UniChar)key stateCallback:(void (^)(InputState *))stateCallback
{
    if (key >= 0x80) {
        return NO;
    }
    const std::string literal = McBopomofo::McBopomofoLM::kLiteralKeyPrefix;
    const auto &readings = _grid->readings();
    size_t cursor = _grid->cursor();
    size_t start = cursor;
    while (start > 0) {
        const std::string &reading = readings[start - 1];
        if (reading.size() != literal.size() + 1 || reading.rfind(literal, 0) != 0 || !isalpha((unsigned char)reading.back())) {
            break;
        }
        start--;
    }
    std::string run;
    for (size_t i = start; i < cursor; i++) {
        run += readings[i].back();
    }
    BOOL isSpace = key == ' ';
    // With a letter key, the whole letters may still be an English word being
    // typed, like "helpf" for helpful.
    if (isSpace) {
        if ([EnglishWords isWord:[NSString stringWithUTF8String:run.c_str()]]) {
            return NO;
        }
    } else if (isalpha(key) && [EnglishWords isWordOrPrefix:[NSString stringWithUTF8String:(run + std::string(1, (char)key)).c_str()]]) {
        return NO;
    }

    // A syllable has 3 keys at most, plus the tone key.
    for (size_t count = std::min<size_t>(3, run.size()); count >= 1; count--) {
        std::string prefix = run.substr(0, run.size() - count);
        if (prefix.size() < 2) {
            continue;
        }
        std::string keys = run.substr(run.size() - count);
        Formosa::Mandarin::BopomofoReadingBuffer buffer(_bpmfReadingBuffer->keyboardLayout());
        BOOL valid = YES;
        for (char k : keys) {
            if (!buffer.isValidKey(k)) {
                valid = NO;
                break;
            }
            buffer.combineKey(k);
        }
        // The keys have to be exactly how the syllable is typed, without a
        // tone, so "one" in "hellone" is not ㄋㄧㄡ (typed "neo" in Hsu), and
        // "ne" (ㄋㄧ) is taken instead.
        if (!valid || buffer.isEmpty() || buffer.hasToneMarker() || buffer.keyboardLayout()->keySequenceFromSyllable(buffer.syllable()) != keys) {
            continue;
        }
        if (!isSpace) {
            if (!buffer.isValidKey((char)key)) {
                continue;
            }
            buffer.combineKey((char)key);
            if (!buffer.hasToneMarker() || buffer.hasToneMarkerOnly()) {
                continue;
            }
        }
        std::string reading = buffer.syllable().composedString();
        if (!_languageModel->hasUnigrams(reading)) {
            continue;
        }
        if (![EnglishWords isWord:[NSString stringWithUTF8String:prefix.c_str()]]) {
            continue;
        }
        for (size_t i = 0; i < count; i++) {
            _grid->deleteReadingBeforeCursor();
        }
        [self _setSmartEnglishMode:NO];
        [self _fixCaseOfEnglishWordBeforeCursor];
        [self _insertAutoSpaceIfNeededBeforeEnglish:NO];
        _grid->insertReading(reading);
        [self _walk];
        stateCallback([self buildInputtingState]);
        return YES;
    }
    return NO;
}

/// Turns the unfinished reading into English and starts the English mode
/// with the text.
- (void)_switchToSmartEnglishWithText:(const std::string &)text
{
    _bpmfReadingBuffer->clear();
    _rawKeysOfReading.clear();
    BOOL digitsOnly = YES;
    for (char c : text) {
        digitsOnly = digitsOnly && isdigit(c);
    }
    [self _insertLiteralText:[NSString stringWithUTF8String:text.c_str()]];
    [self _setSmartEnglishMode:YES];
    _smartEnglishDigitsOnly = digitsOnly;
}

- (void)clear
{
    [self _setSmartEnglishMode:NO];
    [_phrasesPickedInComposition removeAllObjects];
    _readingBeforeSymbolTable.clear();
    _bpmfReadingBuffer->clear();
    _grid->clear();
    _latestWalk = Formosa::Gramambular2::ReadingGrid::WalkResult {};
}

- (void)handleForceCommitWithStateCallback:(void (^)(InputState *))stateCallback
{
    if (_bpmfReadingBuffer->isEmpty() && _grid->length() == 0) {
        // No-op if both are empty.
        return;
    }

    // Upon force-commit, clear the BPMF reading, then "steal" the composing buffer text from the built inputting state.
    _bpmfReadingBuffer->clear();
    InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
    [self _learnFromCommittedComposition];
    [self clear];

    InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:inputting.composingBuffer];
    stateCallback(committing);
}

- (std::string)_currentLayout
{
    NSString *keyboardLayoutName = Preferences.keyboardLayoutName;
    std::string layout = std::string(keyboardLayoutName.UTF8String) + "_";
    return layout;
}

- (BOOL)handleInput:(KeyHandlerInput *)input state:(InputState *)inState stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    _afterPassedDigit = _lastKeyWasPassedDigit;
    _lastKeyWasPassedDigit = NO;
    BOOL handled = [self _handleInput:input state:inState stateCallback:stateCallback errorCallback:errorCallback];
    UniChar charCode = input.charCode;
    _lastKeyWasPassedDigit = !handled && charCode >= '0' && charCode <= '9' && !input.isControlHold && !input.isCommandHold && !input.isOptionHold;
    _afterPassedDigit = NO;
    return handled;
}

- (BOOL)_handleInput:(KeyHandlerInput *)input state:(InputState *)inState stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    InputState *state = inState;
    UniChar charCode = input.charCode;
    BOOL escPressedTwice = _lastKeyWasTrimmingEsc && charCode == 27;
    _lastKeyWasTrimmingEsc = NO;
    McBopomofoEmacsKey emacsKey = input.emacsKey;

    // MARK: Handle Selecting Feature
    if ([state isKindOfClass:[InputStateSelectingFeature class]] ||
        [state isKindOfClass:[InputStateSelectingDateMacro class]]) {
        return [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Handle Big5 Input
    if ([state isKindOfClass:[InputStateBig5 class]]) {
        return [self _handleBig5State:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Handle Chinese Number Input
    if ([state isKindOfClass:[InputStateNumber class]]) {
        BOOL result = [self _handleNumberState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        if (!result) {
            InputStateNumber *numberState = (InputStateNumber *)state;
            if (!numberState.candidates.count) {
                return YES;
            }
            [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        }
        return YES;
    }

    if ([state isKindOfClass:[InputStateTextTemplate class]]) {
        BOOL result = [self _handleTextTemplateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        if (!result) {
            if (!((InputStateTextTemplate *)state).candidateCount) {
                return YES;
            }
            [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        }
        return YES;
    }

    if ([state isKindOfClass:[InputStateIcuTransform class]]) {
        BOOL result = [self _handleIcuTansformState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        if (!result) {
            InputStateIcuTransform *icuTransformState = (InputStateIcuTransform *)state;
            if (!icuTransformState.candidates.count) {
                return YES;
            }
            [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        }
        return YES;
    }

    // if the inputText is empty, it's a function key combination, we ignore it
    if (!input.inputText.length) {
        return NO;
    }

    // if the composing buffer is empty and there's no reading, and there is some function key combination, we ignore it
    BOOL isFunctionKey = (input.isCommandHold || input.isOptionHold || input.isNumericPad) || input.isControlHotKey;
    if (![state isKindOfClass:[InputStateNotEmpty class]] && ![state isKindOfClass:[InputStateAssociatedPhrasesPlain class]] && !([state isKindOfClass:[InputStateAssociatedPhrases class]] && [(InputStateAssociatedPhrases *)state autoTriggered]) && isFunctionKey) {
        return NO;
    }

    // Caps Lock processing : if Caps Lock is on, temporarily disable bopomofo.
    if (charCode == 8 || charCode == 13 || input.isAbsorbedArrowKey || input.isExtraChooseCandidateKey || input.isCursorForward || input.isCursorBackward) {
        // do nothing if backspace is pressed -- we ignore the key
    } else if (input.isCapsLockOn) {
        // process all possible combination, we hope.
        [self clear];
        InputStateEmpty *emptyState = [[InputStateEmpty alloc] init];
        stateCallback(emptyState);

        // first commit everything in the buffer.
        if (input.isShiftHold) {
            return NO;
        }

        // if ASCII but not printable, don't use insertText:replacementRange: as many apps don't handle non-ASCII char insertions.
        if (charCode < 0x80 && !isprint(charCode)) {
            return NO;
        }

        // when shift is pressed, don't do further processing, since it outputs capital letter anyway.
        InputStateCommitting *committingState = [[InputStateCommitting alloc] initWithPoppedText:input.inputText.lowercaseString];
        stateCallback(committingState);
        stateCallback(emptyState);
        return YES;
    }

    if (input.isNumericPad && !Preferences.selectCandidateWithNumericKeypad) {
        if (!input.isLeft && !input.isRight && !input.isDown && !input.isUp && charCode != 32 && isprint(charCode)) {
            [self clear];
            InputStateEmpty *emptyState = [[InputStateEmpty alloc] init];
            stateCallback(emptyState);
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:input.inputText.lowercaseString];
            stateCallback(committing);
            stateCallback(emptyState);
            return YES;
        }
    }

    // MARK: Handle Associated Phrases
    if ([state isKindOfClass:[InputStateAssociatedPhrasesPlain class]]) {
        BOOL result = [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        if (result) {
            return YES;
        }
        state = [[InputStateEmpty alloc] init];
        stateCallback(state);
    }

    if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
        BOOL result = [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
        if (result) {
            return YES;
        }
        if ([(InputStateAssociatedPhrases *)state autoTriggered]) {
            state = [self buildInputtingState];
            stateCallback(state);
        } else {
            return YES;
        }
    }

    // MARK: Handle Candidates
    if ([state isKindOfClass:[InputStateChoosingCandidate class]]) {
        return [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Handle Other States with Menu
    if ([state isKindOfClass:[InputStateSelectingDictionary class]] ||
        [state isKindOfClass:[InputStateShowingCharInfo class]] ||
        [state isKindOfClass:[InputStateCustomMenu class]]) {
        return [self _handleCandidateState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Handle Marking
    if ([state isKindOfClass:[InputStateMarking class]]) {
        InputStateMarking *marking = (InputStateMarking *)state;
        if ([self _handleMarkingState:(InputStateMarking *)state input:input stateCallback:stateCallback errorCallback:errorCallback]) {
            return YES;
        }
        state = [marking convertToInputting];
        stateCallback(state);
    }

    // MARK: Common sentences
    // Tab takes the rest of the common sentence suggested.
    if (input.isTab && !input.isShiftHold && [state isKindOfClass:[InputStateInputting class]] && _bpmfReadingBuffer->isEmpty()) {
        [self buildInputtingState];
        if (_sentenceCompletion.length) {
            NSString *completion = _sentenceCompletion;
            [self _setSmartEnglishMode:NO];
            [self _insertLiteralText:completion];
            stateCallback([self buildInputtingState]);
            return YES;
        }
    }

    BOOL keyConsumedByReading = NO;
    BOOL skipBpmfHandling = input.isReservedKey || input.isControlHold;

    // MARK: Smart Chinese/English Switching
    BOOL smartSwitching = [self _isSmartSwitchingAvailableForInput:input];
    if (smartSwitching && _smartEnglishMode) {
        if (!_smartEnglishDigitsOnly && [self _convertTrailingEnglishToChineseWithKey:charCode stateCallback:stateCallback]) {
            return YES;
        }
        if (charCode == 32) {
            // A space after digits only leaves the English mode, so that a
            // number can be followed by Chinese, like "2026年".
            if (!_smartEnglishDigitsOnly) {
                [self _fixCaseOfEnglishWordBeforeCursor];
                [self _insertLiteralText:@" "];
            }
            [self _setSmartEnglishMode:NO];
            stateCallback([self buildInputtingState]);
            return YES;
        }
        if (charCode < 0x80 && isprint(charCode)) {
            // The key for 、 after digits still types 、, like "1、2、3".
            [self _insertLiteralText:(_smartEnglishDigitsOnly && charCode == '\'') ? @"、" : input.inputText];
            if (isalnum(charCode)) {
                _smartEnglishDigitsOnly = _smartEnglishDigitsOnly && isdigit(charCode);
            } else if (charCode == '\'' && !_smartEnglishDigitsOnly) {
                // An apostrophe after English letters keeps the English mode,
                // like "don't" and "it's".
            } else {
                [self _setSmartEnglishMode:NO];
            }
            stateCallback([self buildInputtingState]);
            [self _appendArithmeticResultAfterKey:charCode stateCallback:stateCallback];
            return YES;
        }
        // Tab lists the completions of the English word, such as associated
        // for "ass".
        if (input.isTab && !input.isShiftHold) {
            if (![self _enterEnglishCompletionWithInput:input stateCallback:stateCallback]) {
                errorCallback();
            }
            return YES;
        }
        // Backspace, Enter, Esc and so on are handled as usual.
        [self _setSmartEnglishMode:NO];
    } else if (smartSwitching) {
        // Tab after an unfinished reading takes the keys as English, and lists
        // the completions, like "hel" (ㄏㄧㄥ in Hsu) and Tab for hello.
        if (input.isTab && !input.isShiftHold && !_bpmfReadingBuffer->isEmpty()) {
            std::string keys = [self _rawKeysOfCurrentReading];
            if (std::all_of(keys.begin(), keys.end(), [](char c) { return isalpha((unsigned char)c); })) {
                [self _switchToSmartEnglishWithText:keys];
                if (![self _enterEnglishCompletionWithInput:input stateCallback:stateCallback]) {
                    stateCallback([self buildInputtingState]);
                }
                return YES;
            }
        }

        // An uppercase letter starts English, like "ChatGPT".
        BOOL isUppercaseLetter = charCode >= 'A' && charCode <= 'Z';
        if (isUppercaseLetter && !Preferences.switchInputSourceUponShiftLetterKeyComboEnabled && Preferences.letterBehavior == 0) {
            [self _switchToSmartEnglishWithText:[self _rawKeysOfCurrentReading] + std::string(1, (char)charCode)];
            stateCallback([self buildInputtingState]);
            return YES;
        }

        // A lowercase letter that is not a key of the keyboard layout, like
        // "q" in Hsu, starts English too, like "quote".
        if (_bpmfReadingBuffer->isEmpty() && charCode >= 'a' && charCode <= 'z' && !_bpmfReadingBuffer->isValidKey((char)charCode)) {
            [self _switchToSmartEnglishWithText:std::string(1, (char)charCode)];
            stateCallback([self buildInputtingState]);
            return YES;
        }

        if (!_bpmfReadingBuffer->isEmpty() && charCode < 0x80 && isprint(charCode) && charCode != 32) {
            if (!skipBpmfHandling && _bpmfReadingBuffer->isValidKey((char)charCode)) {
                // A key that replaces a part of the reading, like the second
                // "p" in "app" (ㄇㄣ, then ㄣ again), does not make Chinese.
                Formosa::Mandarin::BopomofoReadingBuffer tmpBuffer(*_bpmfReadingBuffer);
                tmpBuffer.combineKey((char)charCode);
                if (!tmpBuffer.hasToneMarker() && [self _componentCount:tmpBuffer.syllable()] <= [self _componentCount:_bpmfReadingBuffer->syllable()]) {
                    [self _switchToSmartEnglishWithText:[self _rawKeysOfCurrentReading] + std::string(1, (char)charCode)];
                    stateCallback([self buildInputtingState]);
                    return YES;
                }
            } else if (!isUppercaseLetter) {
                // A digit or a symbol right after an unfinished reading, like
                // "ok?", makes the keys English, and the symbol is kept as is.
                std::string keys = [self _rawKeysOfCurrentReading];
                if (charCode == '\'' && std::all_of(keys.begin(), keys.end(), [](char c) { return isalpha((unsigned char)c); })) {
                    // An apostrophe after English letters starts English, like
                    // "it's" and "we're".
                    [self _switchToSmartEnglishWithText:keys + "'"];
                    stateCallback([self buildInputtingState]);
                    return YES;
                }
                _bpmfReadingBuffer->clear();
                [self _insertLiteralText:[NSString stringWithUTF8String:keys.c_str()]];
                if (isalnum(charCode)) {
                    [self _switchToSmartEnglishWithText:std::string(1, (char)charCode)];
                } else if (charCode == '\'' && std::all_of(keys.begin(), keys.end(), [](char c) { return isdigit((unsigned char)c); })) {
                    // The key for 、 after digits still types 、, like "1、2、3".
                    [self _insertLiteralText:@"、"];
                } else {
                    [self _insertLiteralText:input.inputText];
                }
                stateCallback([self buildInputtingState]);
                return YES;
            }
        }
    }

    // MARK: Handle BPMF Keys

    // see if it's valid BPMF reading
    bool isValidKey = _bpmfReadingBuffer->isValidKey((char)charCode);
    if (!skipBpmfHandling && isValidKey) {
        if (_bpmfReadingBuffer->isEmpty()) {
            _rawKeysOfReading.clear();
        }
        _bpmfReadingBuffer->combineKey((char)charCode);
        _rawKeysOfReading += (char)charCode;
        keyConsumedByReading = YES;

        // if we have a tone marker, we have to insert the reading to the
        // builder in other words, if we don't have a tone marker, we just
        // update the composing buffer
        if (!_bpmfReadingBuffer->hasToneMarker()) {
            stateCallback([self buildInputtingState]);
            return YES;
        }
    }

    // Issue 753
    //
    // This allows users to use tone key to change an existing reading before
    // the current cursor.
    if (_bpmfReadingBuffer->hasToneMarkerOnly() && _grid->readings().size() > 0 && _grid->cursor() > 0 && Preferences.allowChangingPriorTone) {
        size_t cursor = _grid->cursor() - 1;
        const std::string& reading = _grid->readings()[cursor];
        if (!reading.empty() && reading[0] != '_') {
            Formosa::Mandarin::BopomofoReadingBuffer tmpBuffer(_bpmfReadingBuffer->keyboardLayout());
            Formosa::Mandarin::BopomofoSyllable syllable = Formosa::Mandarin::BopomofoSyllable::FromComposedString(reading);
            std::string keys = _bpmfReadingBuffer->keyboardLayout()->keySequenceFromSyllable(syllable);
            for (char k : keys) {
                tmpBuffer.combineKey(k);
            }
            tmpBuffer.combineKey((char)charCode);
            std::string newReading = tmpBuffer.syllable().composedString();
            if (_languageModel->hasUnigrams(newReading)) {
                _bpmfReadingBuffer->clear();
                _grid->deleteReadingBeforeCursor();
                _grid->insertReading(newReading);
                [self _walk];
                InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                stateCallback(inputting);
                return YES;
            }
        }
    }

    BOOL composeReading = isValidKey && _bpmfReadingBuffer->hasToneMarker() && !_bpmfReadingBuffer->hasToneMarkerOnly();

    // see if we have composition if Enter/Space is hit and buffer is not empty
    // this is bit-OR'ed so that the tone marker key is also taken into account
    composeReading |= (!_bpmfReadingBuffer->isEmpty() && (charCode == 32 || charCode == 13));
    if (composeReading) {
        // combine the reading
        std::string reading = _bpmfReadingBuffer->syllable().composedString();

        // see if we have a unigram for this
        if (!_languageModel->hasUnigrams(reading)) {
            if (smartSwitching) {
                // Not a Chinese syllable, like "you" (ㄗㄧㄟ) and a space.
                std::string keys = [self _rawKeysOfCurrentReading];
                _bpmfReadingBuffer->clear();
                if (charCode == 32 || charCode == 13) {
                    [self _insertLiteralText:[NSString stringWithUTF8String:keys.c_str()]];
                    if (charCode == 32) {
                        [self _fixCaseOfEnglishWordBeforeCursor];
                        [self _insertLiteralText:@" "];
                        stateCallback([self buildInputtingState]);
                        return YES;
                    }
                    return [self _handleEnterWithState:[self buildInputtingState] stateCallback:stateCallback errorCallback:errorCallback];
                }
                // The tone key is a letter or a digit typed in English.
                [self _switchToSmartEnglishWithText:keys];
                stateCallback([self buildInputtingState]);
                return YES;
            }
            errorCallback();

            if (Preferences.keepReadingUponCompositionError) {
                stateCallback([self buildInputtingState]);
                return YES;
            }

            _bpmfReadingBuffer->clear();
            if (!_grid->length()) {
                stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
            } else {
                stateCallback([self buildInputtingState]);
            }
            return YES;
        }

        [self _insertAutoSpaceIfNeededBeforeEnglish:NO];
        _grid->insertReading(reading);
        [self _walk];

        // get user override model suggestion
        if (_inputMode != InputModePlainBopomofo) {
            McBopomofo::UserOverrideModel::Suggestion suggestion = _userOverrideModel->suggest(_latestWalk, self.actualCandidateCursorIndex, [NSDate date].timeIntervalSince1970);
            if (!suggestion.empty()) {
                Formosa::Gramambular2::ReadingGrid::Node::OverrideType type = suggestion.forceHighScoreOverride ? Formosa::Gramambular2::ReadingGrid::Node::OverrideType::kOverrideValueWithHighScore : Formosa::Gramambular2::ReadingGrid::Node::OverrideType::kOverrideValueWithScoreFromTopUnigram;
                _grid->overrideCandidate(self.actualCandidateCursorIndex, suggestion.candidate, type);
                [self _walk];
            }
        }

        // then update the text
        _bpmfReadingBuffer->clear();

        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);

        if (_inputMode == InputModeBopomofo && Preferences.associatedPhrasesEnabled) {
            [self handleAssociatedPhraseWithState:(InputStateInputting *)inputting useVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback autoTriggered:YES maxCandidateCount:2];
        } else if (_inputMode == InputModePlainBopomofo) {
            InputStateChoosingCandidate *choosingCandidates = [self _buildCandidateStateFromInputtingState:inputting useVerticalMode:input.useVerticalMode];

            if (choosingCandidates.candidates.count == 1) {
                [self clear];
                NSString *text = choosingCandidates.candidates.firstObject.value;
                NSString *candidateReading = choosingCandidates.candidates.firstObject.reading;
                InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:text];
                stateCallback(committing);

                if (!Preferences.associatedPhrasesEnabled) {
                    InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                    stateCallback(empty);
                } else {
                    InputStateAssociatedPhrasesPlain *associatedPhrases = (InputStateAssociatedPhrasesPlain *)[self buildAssociatedPhrasePlainStateWithReading:candidateReading value:text useVerticalMode:input.useVerticalMode];
                    if (associatedPhrases) {
                        stateCallback(associatedPhrases);
                    } else {
                        InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                        stateCallback(empty);
                    }
                }
            } else {
                stateCallback(choosingCandidates);
            }
        }

        // and tells the client that the key is consumed
        return YES;
    }

    // Indicates that the Bopomofo reading is not-empty but also not composed.
    // The only possibility for this to be true is that when the reading only
    // contains tone markers.
    if (keyConsumedByReading) {
        stateCallback([self buildInputtingState]);
        return true;
    }

    // MARK: Space and Down
    // keyCode 125 = Down, charCode 32 = Space
    if (_bpmfReadingBuffer->isEmpty() &&
        [state isKindOfClass:[InputStateNotEmpty class]] && (input.isExtraChooseCandidateKey || charCode == 32 || (input.useVerticalMode && (input.isVerticalModeOnlyChooseCandidateKey)))) {
        if (charCode == 32) {
            // if the spacebar is NOT set to be a selection key
            if (input.isShiftHold || !Preferences.chooseCandidateUsingSpace) {
                if (_grid->cursor() >= _grid->length()) {
                    NSString *composingBuffer = ((InputStateNotEmpty *)state).composingBuffer;
                    if (composingBuffer.length) {
                        InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:composingBuffer];
                        stateCallback(committing);
                    }
                    [self _learnFromCommittedComposition];
                    [self clear];
                    InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:@" "];
                    stateCallback(committing);
                    InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                    stateCallback(empty);
                } else if (_languageModel->hasUnigrams(" ")) {
                    _grid->insertReading(" ");
                    [self _walk];
                    InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                    stateCallback(inputting);
                }
                return YES;
            }
        }

        size_t originalCursorIndex = _grid->cursor();

        // Note: When the cursor is at the end of the composing buffer and the
        // preference that make McBopomofo be like MS Bopomofo are on, the
        // cursor should be moved to the begin of the last character.
        if (originalCursorIndex == _grid->length() && Preferences.selectPhraseAfterCursorAsCandidate && Preferences.moveCursorAfterSelectingCandidate) {
            _grid->setCursor(originalCursorIndex - 1);
        }
        if (_inputMode == InputModeBopomofo && [self _expandPunctuationToSymbolTableWithInput:input stateCallback:stateCallback]) {
            return YES;
        }
        InputStateChoosingCandidate *choosingCandidates = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:input.useVerticalMode];
        choosingCandidates.originalCursorIndex = originalCursorIndex;
        stateCallback(choosingCandidates);
        return YES;
    }

    // MARK: Esc
    if (charCode == 27) {
        return [self _handleEscWithState:state pressedTwice:escPressedTwice stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Tab
    if (input.isTab) {
        return [self _handleTabState:state shiftIsHold:input.isShiftHold stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Cursor backward
    if (input.isCursorBackward || emacsKey == McBopomofoEmacsKeyBackward) {
        return [self _handleBackwardWithState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK:  Cursor forward
    if (input.isCursorForward || emacsKey == McBopomofoEmacsKeyForward) {
        return [self _handleForwardWithState:state input:input stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Home
    if (input.isHome || emacsKey == McBopomofoEmacsKeyHome) {
        return [self _handleHomeWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: End
    if (input.isEnd || emacsKey == McBopomofoEmacsKeyEnd) {
        return [self _handleEndWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: AbsorbedArrowKey
    if (input.isAbsorbedArrowKey || input.isExtraChooseCandidateKey) {
        return [self _handleAbsorbedArrowKeyWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Backspace
    if (charCode == 8) {
        return [self _handleBackspaceWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Delete
    if (input.isDelete || emacsKey == McBopomofoEmacsKeyDelete) {
        return [self _handleDeleteWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Enter
    if (charCode == 13) {
        if (_inputMode == InputModeBopomofo && input.isControlHold) {
            NSString *string = @"";
            if (Preferences.controlEnterOutput == ControlEnterOutputOff) {
                errorCallback();
                return YES;
            }
            switch (Preferences.controlEnterOutput) {
            case ControlEnterOutputBpmfReading:
                string = [self _currentBpmfReading];
                break;
            case ControlEnterOutputHtmlRuby:
                string = [self _currentHtmlRuby];
                break;
            case ControlEnterOutputBrailleUnicode:
                string = [self _currentBraille:BrailleTypeUnicode];
                break;
            case ControlEnterOutputBrailleAscii:
                string = [self _currentBraille:BrailleTypeAscii];
                break;
            case ControlEnterOutputHanyuPinyin:
                string = [self _currentHanyuPinyin];
                break;
            default:
                break;
            }
            [self clear];

            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:string];
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
            return YES;
        }
        if (Preferences.shiftEnterEnabled && _inputMode == InputModeBopomofo && input.isShiftHold &&
            [state isKindOfClass:[InputStateInputting class]]) {
            return [self handleAssociatedPhraseWithState:(InputStateInputting *)state useVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback autoTriggered:NO maxCandidateCount:0];
        }
        return [self _handleEnterWithState:state stateCallback:stateCallback errorCallback:errorCallback];
    }

    // MARK: Enter Big5 code mode
    if (input.isControlHold && (charCode == '`')) {
        if (Preferences.big5InputEnabled) {
            [self clear];
            if ([state isKindOfClass:[InputStateInputting class]]) {
                InputStateInputting *current = (InputStateInputting *)state;
                NSString *composingBuffer = current.composingBuffer;
                InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:composingBuffer];
                stateCallback(committing);
            }
            InputStateBig5 *big5 = [[InputStateBig5 alloc] initWithCode:@""];
            stateCallback(big5);
            return YES;
        }
    }

    if (input.isControlHold && (input.keyCode == 42)) {
        [self clear];
        if ([state isKindOfClass:[InputStateInputting class]]) {
            InputStateInputting *current = (InputStateInputting *)state;
            NSString *composingBuffer = current.composingBuffer;
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:composingBuffer];
            stateCallback(committing);
        }
        InputStateSelectingFeature *selecting = [[InputStateSelectingFeature alloc] init];
        stateCallback(selecting);
        return YES;
    }

    // MARK: Text templates and symbol table
    if ((char)charCode == '`' && !(input.isControlHold || input.isCommandHold || input.isOptionHold)) {
        if (!_bpmfReadingBuffer->isEmpty()) {
            // If there is still unfinished bpmf reading, ignore the key.
            errorCallback();
            return YES;
        }
        if (_inputMode == InputModeBopomofo) {
            [InputStateTextTemplate createSampleFileIfNeeded];
            if ([state isKindOfClass:[InputStateInputting class]]) {
                [self _learnFromCommittedComposition];
                InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:((InputStateInputting *)state).composingBuffer];
                stateCallback(committing);
            }
            [self clear];
            stateCallback([[InputStateTextTemplate alloc] initWithCode:@""]);
            return YES;
        }
        if ([self _enterSymbolTableWithKey:std::string(McBopomofo::McBopomofoLM::kSymbolsKeyPrefix) input:input stateCallback:stateCallback]) {
            return YES;
        }
    }

    // MARK: Digits
    // In a layout that does not use digits for Bopomofo, such as Hsu, put a
    // digit into the composing buffer, so that Chinese and digits can be
    // typed together without committing first.
    if (charCode >= '0' && charCode <= '9' && !input.isControlHold && !input.isCommandHold && !input.isOptionHold && [state isKindOfClass:[InputStateNotEmpty class]]) {
        std::string reading = std::string("_numpad_") + std::string(1, (char)charCode);
        if (_languageModel->hasUnigrams(reading)) {
            if (!_bpmfReadingBuffer->isEmpty()) {
                errorCallback();
                stateCallback(state);
                return YES;
            }
            _grid->insertReading(reading);
            // Keep the half-width digit, not the full-width one.
            _grid->overrideCandidate(_grid->cursor() - 1, Formosa::Gramambular2::ReadingGrid::Candidate(reading, std::string(1, (char)charCode)));
            [self _walk];
            stateCallback([self buildInputtingState]);
            return YES;
        }
    }

    // MARK: Punctuation
    // if nothing is matched, see if it's a punctuation key for current layout.

    std::string punctuationNamePrefix;
    if (input.isControlHold) {
        punctuationNamePrefix = "_ctrl_punctuation_";
    } else if (Preferences.halfWidthPunctuationEnabled || [self _typesHalfWidthPunctuationAfterAlphanumeric:charCode]) {
        punctuationNamePrefix = "_half_punctuation_";
    } else {
        punctuationNamePrefix = "_punctuation_";
    }
    std::string layout = [self _currentLayout];
    std::string customPunctuation = punctuationNamePrefix + layout + std::string(1, (char)charCode);
    if ([self _handlePunctuation:customPunctuation state:state usingVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback]) {
        [self _appendArithmeticResultAfterKey:charCode stateCallback:stateCallback];
        return YES;
    }

    // if nothing is matched, see if it's a punctuation key.
    std::string punctuation = punctuationNamePrefix + std::string(1, (char)charCode);
    if ([self _handlePunctuation:punctuation state:state usingVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback]) {
        [self _appendArithmeticResultAfterKey:charCode stateCallback:stateCallback];
        return YES;
    }

    if ((char)charCode >= 'A' && (char)charCode <= 'Z') {
        if (Preferences.switchInputSourceUponShiftLetterKeyComboEnabled) {
            [self clear];
            stateCallback([[InputStateSwitchingInputSource alloc] initWithSourceID:Preferences.switchInputSourceUponShiftLetterKeyComboInputSourceID]);
            return NO;
        }
        if (Preferences.letterBehavior == 1) {
            std::string letter = std::string("_letter_") + std::string(1, (char)charCode);
            if ([self _handlePunctuation:letter state:state usingVerticalMode:input.useVerticalMode stateCallback:stateCallback errorCallback:errorCallback]) {
                return YES;
            }
        } else {
            if ([state isKindOfClass:[InputStateNotEmpty class]]) {
                [self clear];
                InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                stateCallback(empty);
                state = empty;
            }
        }
    }

    // A symbol key without a punctuation, such as "/" in the Hsu layout, puts
    // the symbol itself, so that an expression like 10／2＝ can be typed.
    if (_inputMode == InputModeBopomofo && _bpmfReadingBuffer->isEmpty() && charCode > 0x20 && charCode < 0x7f && !isalnum(charCode) && !input.isControlHold && !input.isCommandHold && !input.isOptionHold && ([state isKindOfClass:[InputStateNotEmpty class]] || [state isKindOfClass:[InputStateEmpty class]])) {
        UniChar symbol = (Preferences.halfWidthPunctuationEnabled || [self _typesHalfWidthPunctuationAfterAlphanumeric:charCode]) ? charCode : (UniChar)(charCode + 0xfee0);
        [self _insertLiteralText:[NSString stringWithCharacters:&symbol length:1]];
        stateCallback([self buildInputtingState]);
        [self _appendArithmeticResultAfterKey:charCode stateCallback:stateCallback];
        return YES;
    }

    // still nothing, then we update the composing buffer (some app has
    // strange behavior if we don't do this, "thinking" the key is not
    // actually consumed)
    if ([state isKindOfClass:[InputStateNotEmpty class]] || !_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    return NO;
}

- (BOOL)_handleTabState:(InputState *)state shiftIsHold:(BOOL)shiftIsHold stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (!_grid->length()) {
        return NO;
    }

    if (![state isKindOfClass:[InputStateInputting class]]) {
        errorCallback();
        return YES;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        return YES;
    }

    InputStateChoosingCandidate *candidateState = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:NO];
    NSArray *candidates = candidateState.candidates;
    if (candidates.count == 0) {
        errorCallback();
        return YES;
    }

    auto nodeIter = _latestWalk.findNodeAt(self.actualCandidateCursorIndex);
    if (nodeIter == _latestWalk.nodes.cend()) {
        // Shouldn't happen.
        errorCallback();
        return true;
    }
    Formosa::Gramambular2::ReadingGrid::NodePtr currentNode = *nodeIter;

    size_t currentIndex = 0;
    if (!currentNode->isOverridden()) {
        // If the user never selects a candidate for the node, we start from the
        // first candidate, so the user has a chance to use the unigram with two or
        // more characters when type the tab key for the first time.
        //
        // In other words, if a user type two BPMF readings, but the score of seeing
        // them as two unigrams is higher than a phrase with two characters, the
        // user can just use the longer phrase by typing the tab key.
        InputStateCandidate *candidate = candidates[0];
        if (currentNode->reading() == candidate.reading.UTF8String && currentNode->value() == candidate.value.UTF8String) {
            // If the first candidate is the value of the current node, we use next
            // one.
            if (shiftIsHold) {
                currentIndex = candidates.count - 1;
            } else {
                currentIndex = 1;
            }
        }
    } else {
        for (InputStateCandidate *candidate : candidates) {
            if (currentNode->reading() == candidate.reading.UTF8String && currentNode->value() == candidate.value.UTF8String) {
                if (shiftIsHold) {
                    currentIndex == 0 ? currentIndex = candidates.count - 1 : currentIndex--;
                } else {
                    currentIndex++;
                }
                break;
            }
            currentIndex++;
        }
    }

    if (currentIndex >= candidates.count) {
        currentIndex = 0;
    }

    InputStateCandidate *candidate = candidates[currentIndex];
    size_t originalCursorIndex = _grid->cursor();
    [self fixNodeWithReading:candidate.reading value:candidate.value originalCursorIndex:originalCursorIndex useMoveCursorAfterSelectionSetting:NO];
    InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
    stateCallback(inputting);
    return YES;
}

/// Removes what was typed by mistake before the cursor: an unfinished
/// Bopomofo reading, and the letters, symbols and spaces after the last
/// Chinese character or English word. Letters that start with an English
/// word, like "hello" in "hellojkq", keep the word. Returns NO if there is
/// nothing to remove.
- (BOOL)_trimMistypedTextBeforeCursor
{
    BOOL trimmed = NO;
    if (!_bpmfReadingBuffer->isEmpty()) {
        _bpmfReadingBuffer->clear();
        _rawKeysOfReading.clear();
        trimmed = YES;
    }

    const std::string literal = McBopomofo::McBopomofoLM::kLiteralKeyPrefix;
    auto isLetter = [&](const std::string &reading) {
        return reading.size() == literal.size() + 1 && reading.rfind(literal, 0) == 0 && isalpha((unsigned char)reading.back());
    };
    auto isDigit = [&](const std::string &reading) {
        return IsHalfWidthAlphanumericReading(reading) && !IsEnglishReading(reading);
    };

    while (_grid->cursor() > 0) {
        const auto &readings = _grid->readings();
        size_t cursor = _grid->cursor();
        const std::string &last = readings[cursor - 1];
        // Chinese characters, English words picked from the completions and
        // numbers are kept.
        if (IsChineseReading(last) || (IsEnglishReading(last) && !isLetter(last)) || isDigit(last)) {
            break;
        }
        if (!isLetter(last)) {
            _grid->deleteReadingBeforeCursor();
            trimmed = YES;
            continue;
        }

        size_t start = cursor;
        while (start > 0 && isLetter(readings[start - 1])) {
            start--;
        }
        std::string run;
        for (size_t i = start; i < cursor; i++) {
            run += readings[i].back();
        }
        if ([EnglishWords isWord:@(run.c_str())]) {
            break;
        }
        // Keep a word at the beginning, like "hello" in "hellojkq". Two
        // letters are too often taken as a word, like "ls" in "lsqq".
        size_t keep = 0;
        for (size_t length = run.size() - 1; length >= 3; length--) {
            if ([EnglishWords isWord:@(run.substr(0, length).c_str())]) {
                keep = length;
                break;
            }
        }
        for (size_t i = keep; i < run.size(); i++) {
            _grid->deleteReadingBeforeCursor();
        }
        trimmed = YES;
        if (keep) {
            break;
        }
    }

    if (trimmed) {
        size_t cursor = _grid->cursor();
        BOOL endsWithLetter = cursor > 0 && isLetter(_grid->readings()[cursor - 1]);
        if (!endsWithLetter) {
            [self _setSmartEnglishMode:NO];
        }
        [self _walk];
    }
    return trimmed;
}

- (BOOL)_handleEscWithState:(InputState *)state pressedTwice:(BOOL)pressedTwice stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (Preferences.escTrimsMistypedText) {
        if (!pressedTwice && [self _trimMistypedTextBeforeCursor]) {
            _lastKeyWasTrimmingEsc = YES;
            if (_bpmfReadingBuffer->isEmpty() && !_grid->length()) {
                stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
            } else {
                InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                if (inputting.tooltip.length == 0) {
                    inputting.tooltip = NSLocalizedString(@"Press Esc again to clear all", @"");
                }
                stateCallback(inputting);
            }
            return YES;
        }
        if (!pressedTwice) {
            // Nothing typed by mistake; the next Esc clears everything.
            _lastKeyWasTrimmingEsc = YES;
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            inputting.tooltip = NSLocalizedString(@"Press Esc again to clear all", @"");
            stateCallback(inputting);
            return YES;
        }
        [self clear];
        stateCallback([[InputStateEmptyIgnoringPreviousState alloc] init]);
        return YES;
    }

    BOOL escToClearInputBufferEnabled = Preferences.escToCleanInputBuffer;

    if (escToClearInputBufferEnabled) {
        // if the option is enabled, we clear everything including the composing
        // buffer, walked nodes and the reading.
        [self clear];
        InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
        stateCallback(empty);
    } else {
        // if reading is not empty, we cancel the reading; Apple's built-in
        // Zhuyin (and the erstwhile Hanin) has a default option that Esc
        // "cancels" the current composed character and revert it to
        // Bopomofo reading, in odds with the expectation of users from
        // other platforms

        if (!_bpmfReadingBuffer->isEmpty()) {
            _bpmfReadingBuffer->clear();
            if (!_grid->length()) {
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
            } else {
                InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                stateCallback(inputting);
            }
        }
    }
    return YES;
}

- (BOOL)_handleBackwardWithState:(InputState *)state input:(KeyHandlerInput *)input stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    InputStateInputting *currentState = (InputStateInputting *)state;

    if (input.isShiftHold) {
        // Shift + left
        if (currentState.cursorIndex > 0) {
            if (Preferences.bopomofoFontAnnotationSupportEnabled) {
                currentState = [self _inputtingStateWithMarkingStateUnsupportedTooltip:currentState];
                errorCallback();
                stateCallback(currentState);
            } else {
                NSInteger previousPosition = [currentState.composingBuffer previousUtf16PositionFor:currentState.cursorIndex];
                InputStateMarking *marking = [[InputStateMarking alloc] initWithComposingBuffer:currentState.composingBuffer cursorIndex:currentState.cursorIndex markerIndex:previousPosition readings:[self _currentReadings]];
                marking.tooltipForInputting = currentState.tooltip;
                stateCallback(marking);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
    } else {
        if (_grid->cursor() > 0) {
            _grid->setCursor(_grid->cursor() - 1);
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            stateCallback(inputting);
        } else {
            errorCallback();
            stateCallback(state);
        }
    }
    return YES;
}

- (BOOL)_handleForwardWithState:(InputState *)state input:(KeyHandlerInput *)input stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    InputStateInputting *currentState = (InputStateInputting *)state;

    if (input.isShiftHold) {
        // Shift + Right
        if (currentState.cursorIndex < currentState.composingBuffer.length) {
            if (Preferences.bopomofoFontAnnotationSupportEnabled) {
                currentState = [self _inputtingStateWithMarkingStateUnsupportedTooltip:currentState];
                errorCallback();
                stateCallback(currentState);
            } else {
                NSInteger nextPosition = [currentState.composingBuffer nextUtf16PositionFor:currentState.cursorIndex];
                InputStateMarking *marking = [[InputStateMarking alloc] initWithComposingBuffer:currentState.composingBuffer cursorIndex:currentState.cursorIndex markerIndex:nextPosition readings:[self _currentReadings]];
                marking.tooltipForInputting = currentState.tooltip;
                stateCallback(marking);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
    } else {
        if (_grid->cursor() < _grid->length()) {
            _grid->setCursor(_grid->cursor() + 1);
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            stateCallback(inputting);
        } else {
            errorCallback();
            stateCallback(state);
        }
    }

    return YES;
}

- (BOOL)_handleHomeWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    if (_grid->cursor()) {
        _grid->setCursor(0);
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
    } else {
        errorCallback();
        stateCallback(state);
    }

    return YES;
}

- (BOOL)_handleEndWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
        stateCallback(state);
        return YES;
    }

    if (_grid->cursor() != _grid->length()) {
        _grid->setCursor(_grid->length());
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
    } else {
        errorCallback();
        stateCallback(state);
    }

    return YES;
}

- (BOOL)_handleAbsorbedArrowKeyWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (!_bpmfReadingBuffer->isEmpty()) {
        errorCallback();
    }
    stateCallback(state);
    return YES;
}

- (BOOL)_handleBackspaceWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (_bpmfReadingBuffer->hasToneMarkerOnly()) {
        _bpmfReadingBuffer->clear();
    } else if (_bpmfReadingBuffer->isEmpty()) {
        if (_grid->cursor()) {
            BOOL deletingEnglish = IsEnglishReading(_grid->readings()[_grid->cursor() - 1]);
            _grid->deleteReadingBeforeCursor();
            if (deletingEnglish) {
                [self _removeAutoSpaceAfterDeletingEnglish];
            }
            [self _walk];
        } else {
            errorCallback();
            stateCallback(state);
            return YES;
        }
    } else {
        _bpmfReadingBuffer->backspace();
    }

    if (_bpmfReadingBuffer->isEmpty() && !_grid->length()) {
        InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
        stateCallback(empty);
    } else {
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
    }
    return YES;
}

- (BOOL)_handleDeleteWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    if (_bpmfReadingBuffer->isEmpty()) {
        if (_grid->cursor() != _grid->length()) {
            _grid->deleteReadingAfterCursor();
            [self _walk];
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            if (!inputting.composingBuffer.length) {
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
            } else {
                stateCallback(inputting);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
    } else {
        errorCallback();
        stateCallback(state);
    }

    return YES;
}

- (NSString *)_currentBpmfReading
{
    NSArray *readings = [self _currentReadings];
    NSString *composingBuffer = [readings componentsJoinedByString:@"-"];
    return composingBuffer;
}

- (NSString *)_currentHtmlRuby
{
    std::string composed;
    for (const auto& node : _latestWalk.nodes) {
        std::string key = node->reading();
        std::replace(key.begin(), key.end(), '-', ' ');
        std::string value = node->value();

        // If a key starts with underscore, it is usually for a punctuation or a
        // symbol but not a Bopomofo reading, so we just ignore such case.
        if (key.rfind(std::string("_"), 0) == 0) {
            composed += value;
        } else {
            composed += "<ruby>";
            composed += value;
            composed += "<rp>(</rp><rt>" + key + "</rt><rp>)</rp>";
            composed += "</ruby>";
        }
    }
    return [NSString stringWithUTF8String:composed.c_str()];
}

- (NSString *)_currentBraille:(BrailleType)type
{
    NSMutableString *composingBuffer = [[NSMutableString alloc] init];
    for (const auto& node : _latestWalk.nodes) {
        std::string value = node->currentUnigram().value();
        std::string reading = node->reading();
        if (reading[0] == '_') {
            NSString *punctuation = [[NSString alloc] initWithUTF8String:value.c_str()];
            NSString *converted = [BopomofoBrailleConverter convertFromBopomofo:punctuation type:type];
            [composingBuffer appendString:converted];
        } else {
            std::string delimiter = "-";
            size_t pos = 0;
            std::string token;
            while ((pos = reading.find(delimiter)) != std::string::npos) {
                token = reading.substr(0, pos);
                NSString *tokenString = [[NSString alloc] initWithUTF8String:token.c_str()];
                NSString *converted = [BopomofoBrailleConverter convertFromBopomofo:tokenString type:type];
                [composingBuffer appendString:converted];
                reading.erase(0, pos + delimiter.length());
            }
            NSString *tokenString = [[NSString alloc] initWithUTF8String:reading.c_str()];
            NSString *converted = [BopomofoBrailleConverter convertFromBopomofo:tokenString type:type];
            [composingBuffer appendString:converted];
        }
    }
    return composingBuffer;
}

- (NSString *)_currentHanyuPinyin
{
    NSMutableArray *array = [[NSMutableArray alloc] init];
    for (const auto& node : _latestWalk.nodes) {
        std::string key = node->reading();
        std::string value = node->value();

        if (key.rfind(std::string("_"), 0) == 0) {
            [array addObject:[NSString stringWithUTF8String:value.c_str()]];
        } else {
            size_t start = 0, end;
            std::string delimiter = "-";
            while ((end = key.find(delimiter, start)) != std::string::npos) {
                auto component = key.substr(start, end - start);
                Formosa::Mandarin::BopomofoSyllable syllable = Formosa::Mandarin::BopomofoSyllable::FromComposedString(component);
                std::string hanyuPinyin = syllable.HanyuPinyinString(false, false);
                [array addObject:[NSString stringWithUTF8String:hanyuPinyin.c_str()]];
                start = end + 1;
            }
            auto component = key.substr(start);
            Formosa::Mandarin::BopomofoSyllable syllable = Formosa::Mandarin::BopomofoSyllable::FromComposedString(component);
            std::string hanyuPinyin = syllable.HanyuPinyinString(false, false);
            [array addObject:[NSString stringWithUTF8String:hanyuPinyin.c_str()]];
        }
    }
    return [array componentsJoinedByString:@""];
}

- (BOOL)_handleEnterWithState:(InputState *)state stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (![state isKindOfClass:[InputStateInputting class]]) {
        return NO;
    }

    [self _learnFromCommittedComposition];
    [self clear];

    InputStateInputting *current = (InputStateInputting *)state;
    NSString *composingBuffer = current.composingBuffer;
    InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:composingBuffer];
    stateCallback(committing);
    InputStateEmpty *empty = [[InputStateEmpty alloc] init];
    stateCallback(empty);
    return YES;
}

- (BOOL)_handlePunctuation:(std::string)customPunctuation state:(InputState *)state usingVerticalMode:(BOOL)useVerticalMode stateCallback:(void (^)(InputState *))stateCallback errorCallback:(void (^)(void))errorCallback
{
    if (!_languageModel->hasUnigrams(customPunctuation)) {
        return NO;
    }

    if (Preferences.repeatedPunctuationToSelectCandidateEnabled) {
        size_t prefixCursorIndex = _grid->cursor();
        size_t actualPrefixCursorIndex = prefixCursorIndex > 0 ? prefixCursorIndex - 1 : 0;
        size_t accumulatedCursor = 0;
        auto nodeIter = _latestWalk.findNodeAt(actualPrefixCursorIndex, &accumulatedCursor);
        if (nodeIter != _latestWalk.nodes.cend()) {
            Formosa::Gramambular2::ReadingGrid::NodePtr currentNode = *nodeIter;
            if (currentNode != nullptr && currentNode->reading() == customPunctuation) {
                auto candidates = _grid->candidatesAt(actualPrefixCursorIndex);
                if (candidates.size() > 1) {
                    if (Preferences.selectPhraseAfterCursorAsCandidate) {
                        _grid->setCursor(actualPrefixCursorIndex);
                    }
                    [self _handleTabState:state shiftIsHold:NO stateCallback:stateCallback errorCallback:errorCallback];
                    _grid->setCursor(prefixCursorIndex);
                    stateCallback([self buildInputtingState]);
                    return YES;
                }
            }
        }
    }

    if (_bpmfReadingBuffer->isEmpty()) {
        _grid->insertReading(customPunctuation);
        [self _walk];
    } else { // If there is still unfinished bpmf reading, ignore the punctuation
        errorCallback();
        stateCallback(state);
        return YES;
    }

    InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
    stateCallback(inputting);

    if (_inputMode == InputModeBopomofo && Preferences.associatedPhrasesEnabled) {
        [self handleAssociatedPhraseWithState:(InputStateInputting *)inputting useVerticalMode:useVerticalMode stateCallback:stateCallback errorCallback:errorCallback autoTriggered:YES maxCandidateCount:0];
    } else if (_inputMode == InputModePlainBopomofo && _bpmfReadingBuffer->isEmpty()) {
        InputStateChoosingCandidate *candidateState = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:useVerticalMode];

        if (candidateState.candidates.count == 1) {
            [self clear];
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:candidateState.candidates.firstObject.value];
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
        } else {
            stateCallback(candidateState);
        }
    }
    return YES;
}

- (BOOL)_handleMarkingState:(InputStateMarking *)state
                      input:(KeyHandlerInput *)input
              stateCallback:(void (^)(InputState *))stateCallback
              errorCallback:(void (^)(void))errorCallback
{
    UniChar charCode = input.charCode;

    if (charCode == 27) {
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
        return YES;
    }

    // Enter
    if (charCode == 13) {
        if (![self.delegate keyHandler:self didRequestWriteUserPhraseWithState:state]) {
            errorCallback();
            return YES;
        }
        InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
        stateCallback(inputting);
        return YES;
    }

    // Dictionary look up
    if ([input.inputText isEqualToString:@"?"]) {
        if (state.markedRange.length > 0) {
            InputStateSelectingDictionary *newState = [[InputStateSelectingDictionary alloc] initWithPreviousState:state selectedString:state.selectedText selectedIndex:0];
            stateCallback(newState);
            return YES;
        }
    }

    // Shift + left
    if ((input.isCursorBackward || input.emacsKey == McBopomofoEmacsKeyBackward)
        && (input.isShiftHold)) {
        NSUInteger index = state.markerIndex;
        if (index > 0) {
            index = [state.composingBuffer previousUtf16PositionFor:index];
            InputStateMarking *marking = [[InputStateMarking alloc] initWithComposingBuffer:state.composingBuffer cursorIndex:state.cursorIndex markerIndex:index readings:state.readings];
            marking.tooltipForInputting = state.tooltipForInputting;

            if (marking.markedRange.length == 0) {
                InputState *inputting = [marking convertToInputting];
                stateCallback(inputting);
            } else {
                stateCallback(marking);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
        return YES;
    }

    // Shift + Right
    if ((input.isCursorForward || input.emacsKey == McBopomofoEmacsKeyForward)
        && (input.isShiftHold)) {
        NSUInteger index = state.markerIndex;
        if (index < state.composingBuffer.length) {
            index = [state.composingBuffer nextUtf16PositionFor:index];
            InputStateMarking *marking = [[InputStateMarking alloc] initWithComposingBuffer:state.composingBuffer cursorIndex:state.cursorIndex markerIndex:index readings:state.readings];
            marking.tooltipForInputting = state.tooltipForInputting;
            if (marking.markedRange.length == 0) {
                InputState *inputting = [marking convertToInputting];
                stateCallback(inputting);
            } else {
                stateCallback(marking);
            }
        } else {
            errorCallback();
            stateCallback(state);
        }
        return YES;
    }
    return NO;
}

- (BOOL)_handleCandidateState:(InputState *)state
                        input:(KeyHandlerInput *)input
                stateCallback:(void (^)(InputState *))stateCallback
                errorCallback:(void (^)(void))errorCallback;
{
    NSString *inputText = input.inputText;
    UniChar charCode = input.charCode;
    VTCandidateController *gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];

    if ([state isKindOfClass:[InputStateAssociatedPhrases class]] &&
        [(InputStateAssociatedPhrases *)state autoTriggered]
        ) {
        if (input.isTab) {
            InputStateAssociatedPhrases *exapneded = [(InputStateAssociatedPhrases *)state toggleWithAutoTriggered:NO];
            stateCallback(exapneded);
            return YES;
        }
        if (input.isShiftHold && (charCode == 13 || input.isEnter)) {
            [self.delegate keyHandler:self didSelectCandidateAtIndex:gCurrentCandidateController.selectedCandidateIndex candidateController:gCurrentCandidateController];
            return YES;
        }
        return NO;
    }


    // In a grid, a candidate is picked with two keys: the first one picks a
    // row, and the second one a candidate in that row.
    NSInteger gridKeyLabelIndex = NSNotFound;
    if ([gCurrentCandidateController isKindOfClass:[VTGridCandidateController class]]) {
        VTGridCandidateController *grid = (VTGridCandidateController *)gCurrentCandidateController;
        for (NSUInteger j = 0, c = grid.keyLabels.count; j < c; j++) {
            if ([inputText compare:grid.keyLabels[j].key options:NSCaseInsensitiveSearch] == NSOrderedSame) {
                gridKeyLabelIndex = j;
                break;
            }
        }
        if (gridKeyLabelIndex != NSNotFound && grid.isChoosingRow) {
            if (![grid chooseRowAtKeyLabelIndex:gridKeyLabelIndex]) {
                errorCallback();
            }
            return YES;
        }
        if (!grid.isChoosingRow && ((charCode == 8) || input.isDelete)) {
            [grid cancelChoosingCandidateInRow];
            return YES;
        }
    }

    if ([state isKindOfClass:[InputChoosingPunctuationList class]] && gridKeyLabelIndex == NSNotFound) {
        if ([input.inputText isEqualToString:@"`"]) {
            if (Preferences.selectPhraseAfterCursorAsCandidate) {
                _grid->deleteReadingAfterCursor();
            } else {
                _grid->deleteReadingBeforeCursor();
            }
            [self _walk];
            if (_grid->length()) {
                [self handleForceCommitWithStateCallback:stateCallback];
            } else {
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
            }
            InputStateSelectingFeature *selectingFeature = [[InputStateSelectingFeature alloc] init];
            stateCallback(selectingFeature);
            return YES;
        }

        std::string key = "_punctuation_list_" + std::string(input.inputText.UTF8String);
        if (_languageModel->hasUnigrams(key)) {
            if (Preferences.selectPhraseAfterCursorAsCandidate) {
                _grid->deleteReadingAfterCursor();
            } else {
                _grid->deleteReadingBeforeCursor();
            }
            _readingBeforeSymbolTable.clear();
            if (_inputMode != InputModePlainBopomofo) {
                // Show the symbols of the key, followed by the whole symbol
                // table.
                [self _walk];
                if ([self _enterSymbolTableWithKey:std::string(McBopomofo::McBopomofoLM::kSymbolsKeyPrefix) + key input:input stateCallback:stateCallback]) {
                    return YES;
                }
            }
            _grid->insertReading(key);
            [self _walk];
            if (_inputMode == InputModePlainBopomofo) {
                InputStateChoosingCandidate *candidateState = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:input.useVerticalMode];
                if (candidateState.candidates.count == 1) {
                    [self clear];
                    InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:candidateState.candidates.firstObject.value];
                    stateCallback(committing);
                    InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                    stateCallback(empty);
                } else {
                    stateCallback(candidateState);
                }
            } else {
                InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                stateCallback(inputting);
            }
            return YES;
        }
    }

    BOOL cancelCandidateKey = (charCode == 27) || (charCode == 8) || input.isDelete;

    BOOL isCursorMovingLeft = NO;
    BOOL isCursorMovingRight = NO;

    if ([state isKindOfClass:[InputChoosingPunctuationList class]]) {
        // Not allowed to move the cursor in the punctuation list mode.
        isCursorMovingLeft = NO;
        isCursorMovingRight = NO;
    } else if (input.isShiftHold) {
        isCursorMovingLeft = input.isLeft;
        isCursorMovingRight = input.isRight;
    } else {
        switch (Preferences.allowMovingCursorWhenChoosingCandidates) {
        case MovingCursorKeyUseJK:
            isCursorMovingLeft = [input.inputText isEqualToString:@"j"];
            isCursorMovingRight = [input.inputText isEqualToString:@"k"];
            break;
        case MovingCursorKeyUseHL:
            isCursorMovingLeft = [input.inputText isEqualToString:@"h"];
            isCursorMovingRight = [input.inputText isEqualToString:@"l"];
            break;
        default:
            break;
        }
    }

    if ([state isKindOfClass:[InputStateChoosingCandidate class]] && (isCursorMovingLeft || isCursorMovingRight)) {
        if (isCursorMovingLeft) {
            size_t cursor = _grid->cursor();
            if (cursor > 0) {
                cursor--;
                _grid->setCursor(cursor);
            } else {
                errorCallback();
                return YES;
            }
        } else if (isCursorMovingRight) {
            size_t cursor = _grid->cursor();
            if (cursor < _grid->length()) {
                cursor++;
                _grid->setCursor(cursor);
            } else {
                errorCallback();
                return YES;
            }
        }
        InputState *newState = [self _buildCandidateStateFromInputtingState:(InputStateInputting *)[self buildInputtingState] useVerticalMode:[(InputStateChoosingCandidate *)state useVerticalMode]];
        stateCallback(newState);
        return YES;
    }

    NSArray *invalidPrefixArray = @[
        @"_half_punctuation_",
        @"_ctrl_punctuation_",
        @"_letter_",
        @"_number_",
        @"_punctuation_",
    ];

    if (_inputMode == InputModeBopomofo && [state isKindOfClass:[InputStateChoosingCandidate class]]) {
        BOOL isPlusKey = [input.inputText isEqualToString:@"="] || [input.inputText isEqualToString:@"+"];
        BOOL isMinusKey = [input.inputText isEqualToString:@"-"] || [input.inputText isEqualToString:@"_"];
        if (isPlusKey || isMinusKey) {
            InputStateChoosingCandidate *currentState = (InputStateChoosingCandidate *)state;
            NSInteger index = gCurrentCandidateController.selectedCandidateIndex;
            InputStateCandidate *candidate = currentState.candidates[index];
            NSString *reading = candidate.reading;

            // The vlalue of a candidate might be an expanced input macro, and
            // we should not let the users to boost or exclude such candidates.
            //
            // In other words, we should forbid the candidates whose value
            // is not equal to the raw value.
            if (![candidate.value isEqualToString:candidate.rawValue]) {
                return YES;
            }

            // Symbols, punctuation, English and the like cannot be boosted or
            // excluded, but a single character can, such as excluding 你 to
            // have 妳 first.
            if ([reading hasPrefix:@"_"] || candidate.value.length == 0
                || [candidate.value rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound) {
                errorCallback();
                return YES;
            }

            __weak __typeof__(self) weakSelf = self;
            NSMutableArray *entries = [[NSMutableArray alloc] init];
            NSString *title = @"";
            if (isPlusKey) {
                void (^callback)(void) = ^{
                    __strong __typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf) {
                        return;
                    }
                    [strongSelf.delegate keyHandler:strongSelf didRequestBoostScoreForPhrase:candidate.value reading:reading];
                    [strongSelf.delegate keyHandlerDidRequestReloadLanguageModel:strongSelf];
                    [strongSelf _walk];
                    InputStateInputting *inputting = (InputStateInputting *)[strongSelf buildInputtingState];
                    stateCallback(inputting);
                };
                InputStateCustomMenuEntry *boost = [[InputStateCustomMenuEntry alloc] initWithTitle:NSLocalizedString(@"Boost", @"") callback: callback];
                [entries addObject:boost];
                title = [NSString stringWithFormat:NSLocalizedString(@"Do you want to boost the score of the phrase \"%@\"?", @""), candidate.value];
            } else if (isMinusKey) {
                void (^callback)(void) = ^{
                    __strong __typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf) {
                        return;
                    }
                    [strongSelf.delegate keyHandler:strongSelf didRequestExcludePhrase:candidate.value reading:reading];
                    [strongSelf.delegate keyHandlerDidRequestReloadLanguageModel:strongSelf];
                    [strongSelf _walk];
                    InputStateInputting *inputting = (InputStateInputting *)[strongSelf buildInputtingState];
                    stateCallback(inputting);
                };
                InputStateCustomMenuEntry *exclude = [[InputStateCustomMenuEntry alloc] initWithTitle:NSLocalizedString(@"Exclude", @"") callback:callback];
                [entries addObject:exclude];
                title = [NSString stringWithFormat:NSLocalizedString(@"Do you want to exclude the phrase \"%@\"?", @""), candidate.value];
            }
            void (^cancalCallback)(void) = ^{
                stateCallback(currentState);
                gCurrentCandidateController.selectedCandidateIndex = index;
            };
            InputStateCustomMenuEntry *cancel = [[InputStateCustomMenuEntry alloc] initWithTitle:NSLocalizedString(@"Cancel", @"") callback:cancalCallback];
            [entries addObject:cancel];

            InputStateCustomMenu *confirm = [[InputStateCustomMenu alloc] initWithComposingBuffer:[currentState composingBuffer] cursorIndex:[currentState cursorIndex] title:title entries:entries previousState:currentState selectedIndex:index];
            stateCallback(confirm);
            return YES;
        }
    }

    // Handle "?" question mark
    if (_inputMode == InputModeBopomofo && [input.inputText isEqualToString:@"?"]) {
        if ([state isKindOfClass:[InputStateShowingCharInfo class]] ||
            [state isKindOfClass:[InputStateSelectingDictionary class]]) {
            cancelCandidateKey = YES;
        } else if ([state isKindOfClass:[InputStateChoosingCandidate class]]) {
            InputStateChoosingCandidate *currentState = (InputStateChoosingCandidate *)state;
            NSInteger index = gCurrentCandidateController.selectedCandidateIndex;
            InputStateCandidate *candidate = currentState.candidates[index];
            NSString *reading = candidate.reading;
            for (NSString *invalidPrefix in invalidPrefixArray) {
                if ([reading hasPrefix:invalidPrefix]) {
                    errorCallback();
                    return YES;
                }
            }

            NSString *selectedPhrase = candidate.displayText;
            InputStateSelectingDictionary *newState = [[InputStateSelectingDictionary alloc] initWithPreviousState:currentState selectedString:selectedPhrase selectedIndex:index];
            stateCallback(newState);
            return YES;
        } else if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
            if ([(InputStateAssociatedPhrases *)state autoTriggered]) {
                return NO;
            }
        }
    }

    if (cancelCandidateKey) {
        if ([state isKindOfClass:[InputStateShowingCharInfo class]]) {
            InputStateShowingCharInfo *current = (InputStateShowingCharInfo *)state;
            NSInteger selectedIndex = current.previousState.selectedIndex;
            InputStateNotEmpty *newState = current.previousState.previousState;
            stateCallback(newState);
            gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
            gCurrentCandidateController.selectedCandidateIndex = selectedIndex;
        } else if ([state isKindOfClass:[InputStateSelectingDictionary class]]) {
            InputStateSelectingDictionary *current = (InputStateSelectingDictionary *)state;
            NSInteger selectedIndex = current.selectedIndex;
            InputStateNotEmpty *newState = current.previousState;
            stateCallback(newState);
            gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
            gCurrentCandidateController.selectedCandidateIndex = selectedIndex;
        } else if ([state isKindOfClass:[InputStateCustomMenu class]]) {
            InputStateCustomMenu *current = (InputStateCustomMenu *)state;
            NSInteger selectedIndex = current.selectedIndex;
            InputStateNotEmpty *newState = current.previousState;
            stateCallback(newState);
            gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
            gCurrentCandidateController.selectedCandidateIndex = selectedIndex;
        } else if ([state isKindOfClass:[InputStateSelectingFeature class]]) {
            [self clear];
            InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
            stateCallback(empty);
        } else if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
            if ([(InputStateAssociatedPhrases *)state autoTriggered]) {
                return NO;
            }

            InputStateAssociatedPhrases *current = (InputStateAssociatedPhrases *)state;
            NSInteger selectedIndex = current.selectedIndex;
            InputStateNotEmpty *newState = current.previousState;
            stateCallback(newState);
            gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
            gCurrentCandidateController.selectedCandidateIndex = selectedIndex;
        } else if ([state isKindOfClass:[InputStateAssociatedPhrasesPlain class]]) {
            [self clear];
            InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
            stateCallback(empty);
        } else if (_inputMode == InputModePlainBopomofo) {
            [self clear];
            InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
            stateCallback(empty);
        } else if ([state isKindOfClass:[InputChoosingPunctuationList class]]) {
            _grid->setCursor(((InputStateChoosingCandidate *)state).originalCursorIndex);
            _grid->deleteReadingBeforeCursor();
            // Put back the punctuation that the symbol table replaced.
            if (!_readingBeforeSymbolTable.empty()) {
                _grid->insertReading(_readingBeforeSymbolTable);
                _readingBeforeSymbolTable.clear();
            }

            if (_grid->length() == 0) {
                [self clear];
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
            } else {
                [self _walk];
                InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
                stateCallback(inputting);
            }
        } else if ([state isKindOfClass:[InputStateChoosingCandidate class]]) {
            size_t originalCursorIndex = ((InputStateChoosingCandidate *)state).originalCursorIndex;
            _grid->setCursor(originalCursorIndex);
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            stateCallback(inputting);
        } else {
            InputStateInputting *inputting = (InputStateInputting *)[self buildInputtingState];
            stateCallback(inputting);
        }
        // Note:  We do not need to handle cancel key for Number Input state here.
        return YES;
    }

    if (charCode == 13 || input.isEnter) {

        if ([state isKindOfClass:[InputStateNumber class]]) {
            InputStateNumber *numberState = (InputStateNumber *)state;
            NSUInteger index = gCurrentCandidateController ? gCurrentCandidateController.selectedCandidateIndex : 0;
            NSString *candidate = [numberState.candidates objectAtIndex:index];
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:candidate];
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
            return YES;
        }

        if ([state isKindOfClass:[InputStateTextTemplate class]]) {
            InputStateTextTemplate *templateState = (InputStateTextTemplate *)state;
            NSUInteger index = gCurrentCandidateController ? gCurrentCandidateController.selectedCandidateIndex : 0;
            if (index < (NSUInteger)templateState.candidateCount) {
                stateCallback([[InputStateCommitting alloc] initWithPoppedText:[templateState textAt:index]]);
            }
            stateCallback([[InputStateEmpty alloc] init]);
            return YES;
        }

        if ([state isKindOfClass:[InputStateIcuTransform class]]) {
            InputStateIcuTransform *transformState = (InputStateIcuTransform *)state;
            NSUInteger index = gCurrentCandidateController ? gCurrentCandidateController.selectedCandidateIndex : 0;
            NSString *candidate = [transformState.candidates objectAtIndex:index];
            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:candidate];
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
            return YES;
        }

        // Find associated phrases from the chosen candidate.

        if (Preferences.shiftEnterEnabled &&
            _inputMode == InputModeBopomofo &&
            input.isShiftHold &&
            [state isKindOfClass:[InputStateChoosingCandidate class]]) {
            InputStateChoosingCandidate *current = (InputStateChoosingCandidate *)state;
            NSInteger selectedCandidateIndex = gCurrentCandidateController.selectedCandidateIndex;
            InputStateCandidate *candidate = current.candidates[selectedCandidateIndex];
            NSString *prefixReading = candidate.reading;
            NSString *prefixValue = candidate.value;

            BuildAssociatedPhraseParams *params = [[BuildAssociatedPhraseParams alloc] init];
            params.previousState = current;
            params.prefixCursorIndex = [self computeActualCursorIndex:current.originalCursorIndex];
            params.reading = prefixReading;
            params.value = prefixValue;
            params.candidateIndex = 0;
            params.useVerticalMode = current.useVerticalMode;
            params.autoTriggered = NO;
            InputState *newState = [self buildAssociatedPhraseStateWithParams:params];
            if (newState) {
                stateCallback(newState);
            } else {
                errorCallback();
            }
            return YES;
        }
        if ([state isKindOfClass:[InputStateAssociatedPhrasesPlain class]]) {
            [self clear];
            InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
            stateCallback(empty);
            return YES;
        }

        [self.delegate keyHandler:self didSelectCandidateAtIndex:gCurrentCandidateController.selectedCandidateIndex candidateController:gCurrentCandidateController];
        return YES;
    }

    // Handle space key
    if (charCode == 32 && [state isKindOfClass:[InputStateAssociatedPhrases class]]) {
        if ([(InputStateAssociatedPhrases *)state autoTriggered]) {
            return NO;
        }
    }

    BOOL isPageDown = NO;
    BOOL isPageUp = NO;
    isPageDown = charCode == 32 || input.isPageDown || input.emacsKey == McBopomofoEmacsKeyNextPage;
    isPageUp = input.isPageUp;
    switch (Preferences.allowMovingCursorWhenChoosingCandidates) {
    case MovingCursorKeyUseJK:
        isPageDown = isPageDown || [input.inputText isEqualToString:@"l"];
        isPageUp = isPageUp || [input.inputText isEqualToString:@"h"];
        break;
    case MovingCursorKeyUseHL:
        isPageDown = isPageDown || [input.inputText isEqualToString:@"k"];
        isPageUp = isPageUp || [input.inputText isEqualToString:@"j"];
        break;
    default:
        break;
    }

    if (isPageDown) {
        if ([state isKindOfClass:[InputStateAssociatedPhrases class]] && [(InputStateAssociatedPhrases *)state autoTriggered]) {
            return NO;
        }

        BOOL updated = [gCurrentCandidateController showNextPage];
        if (!updated) {
            errorCallback();
        }
        return YES;
    }

    if (isPageUp) {
        if ([state isKindOfClass:[InputStateAssociatedPhrases class]] && [(InputStateAssociatedPhrases *)state autoTriggered]) {
            return NO;
        }

        BOOL updated = [gCurrentCandidateController showPreviousPage];
        if (!updated) {
            errorCallback();
        }
        return YES;
    }

    NSInteger candidateCount = 0;
    if ([state conformsToProtocol:@protocol(CandidateProvider)]) {
        candidateCount = ((id<CandidateProvider>)state).candidateCount;
    }

    // In a grid, the arrow keys move the highlight in their directions.
    if ([gCurrentCandidateController isKindOfClass:[VTGridCandidateController class]] &&
        (input.isLeft || input.isRight || input.isUp || input.isDown)) {
        VTGridCandidateController *grid = (VTGridCandidateController *)gCurrentCandidateController;
        BOOL updated = NO;
        if (input.isLeft) {
            updated = [grid highlightPreviousCandidate];
        } else if (input.isRight) {
            updated = [grid highlightNextCandidate];
        } else if (input.isUp) {
            updated = [grid highlightCandidateInPreviousRow];
        } else {
            updated = [grid highlightCandidateInNextRow];
        }
        if (!updated) {
            errorCallback();
        }
        return YES;
    }


    if (input.isLeft) {
        if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
            if ([(InputStateAssociatedPhrases *)state autoTriggered] ) {
                if ([gCurrentCandidateController isKindOfClass:[VTHorizontalCandidateController class]]) {
                    if (gCurrentCandidateController.selectedCandidateIndex == 0) {
                        return NO;
                    }
                } else {
                    return NO;
                }
                if (input.isShiftHold) {
                    return NO;
                }
            }
        }

        if ([gCurrentCandidateController isKindOfClass:[VTHorizontalCandidateController class]]) {
            BOOL updated = [gCurrentCandidateController highlightPreviousCandidate];
            if (!updated) {
                errorCallback();
            }
        } else {
            BOOL updated = [gCurrentCandidateController showPreviousPage];
            if (!updated) {
                errorCallback();
            }
        }
        return YES;
    }

    if (input.emacsKey == McBopomofoEmacsKeyBackward) {
        BOOL updated = [gCurrentCandidateController highlightPreviousCandidate];
        if (!updated) {
            errorCallback();
        }
        return YES;
    }

    if (input.isRight) {
        if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
            if ([(InputStateAssociatedPhrases *)state autoTriggered] ) {
                if ([gCurrentCandidateController isKindOfClass:[VTHorizontalCandidateController class]]) {
                    if (gCurrentCandidateController.selectedCandidateIndex == candidateCount - 1) {
                        return NO;
                    }
                } else {
                    return NO;
                }
                if (input.isShiftHold) {
                    return NO;
                }
            }
        }

        if ([gCurrentCandidateController isKindOfClass:[VTHorizontalCandidateController class]]) {
            BOOL updated = [gCurrentCandidateController highlightNextCandidate];
            if (!updated) {
                errorCallback();
            }
        } else {
            BOOL updated = [gCurrentCandidateController showNextPage];
            if (!updated) {
                errorCallback();
            }
        }
        return YES;
    }

    if (input.emacsKey == McBopomofoEmacsKeyForward) {
        BOOL updated = [gCurrentCandidateController highlightNextCandidate];
        if (!updated) {
            errorCallback();
        }
        return YES;
    }

    if (input.isUp) {
        if ([gCurrentCandidateController isKindOfClass:[VTHorizontalCandidateController class]]) {
            BOOL updated = [gCurrentCandidateController showPreviousPage];
            if (!updated) {
                errorCallback();
            }
        } else {
            BOOL updated = [gCurrentCandidateController highlightPreviousCandidate];
            if (!updated) {
                errorCallback();
            }
        }
        return YES;
    }

    if (input.isDown) {
        if ([gCurrentCandidateController isKindOfClass:[VTHorizontalCandidateController class]]) {
            BOOL updated = [gCurrentCandidateController showNextPage];
            if (!updated) {
                errorCallback();
            }
        } else {
            BOOL updated = [gCurrentCandidateController highlightNextCandidate];
            if (!updated) {
                errorCallback();
            }
        }
        return YES;
    }

    if (input.isHome || input.emacsKey == McBopomofoEmacsKeyHome) {
        if (gCurrentCandidateController.selectedCandidateIndex == 0) {
            errorCallback();
        } else {
            gCurrentCandidateController.selectedCandidateIndex = 0;
        }

        return YES;
    }

    if (!candidateCount) {
        return NO;
    }

    if ((input.isEnd || input.emacsKey == McBopomofoEmacsKeyEnd) && candidateCount > 0) {
        if (gCurrentCandidateController.selectedCandidateIndex == candidateCount - 1) {
            errorCallback();
        } else {
            gCurrentCandidateController.selectedCandidateIndex = candidateCount - 1;
        }
        return YES;
    }

    BOOL useInputTextIgnoringModifiers = NO;
    if ([state isKindOfClass:[InputStateAssociatedPhrasesPlain class]] ||
        [state isKindOfClass:[InputStateNumber class]] ||
        [state isKindOfClass:[InputStateIcuTransform class]] ||
        [state isKindOfClass:[InputStateTextTemplate class]]) {
        useInputTextIgnoringModifiers = YES;
    } else if ([state isKindOfClass:[InputStateAssociatedPhrases class]]) {
        useInputTextIgnoringModifiers = [(InputStateAssociatedPhrases *)state autoTriggered];
    }

    if (useInputTextIgnoringModifiers) {
        if (!input.isShiftHold) {
            return NO;
        }
    }

    NSInteger index = NSNotFound;
    NSString *match;

    if (useInputTextIgnoringModifiers) {
        match = input.inputTextIgnoringModifiers;
    } else {
        match = inputText;
    }

    for (NSUInteger j = 0, c = gCurrentCandidateController.keyLabels.count; j < c; j++) {
        VTCandidateKeyLabel *label = gCurrentCandidateController.keyLabels[j];
        if ([match compare:label.key options:NSCaseInsensitiveSearch] == NSOrderedSame) {
            index = j;
            break;
        }
    }

    if (index != NSNotFound) {
        NSUInteger candidateIndex = [gCurrentCandidateController candidateIndexAtKeyLabelIndex:index];

        if (candidateIndex != NSUIntegerMax) {
            [self.delegate keyHandler:self didSelectCandidateAtIndex:candidateIndex candidateController:gCurrentCandidateController];
            return YES;
        }
    }

    if (useInputTextIgnoringModifiers) {
        return NO;
    }

    if (_inputMode == InputModePlainBopomofo) {
        std::string layout = [self _currentLayout];
        std::string punctuationNamePrefix;
        if (input.isControlHold) {
            punctuationNamePrefix = "_ctrl_punctuation_";
        } else if (Preferences.halfWidthPunctuationEnabled) {
            punctuationNamePrefix = "_half_punctuation_";
        } else {
            punctuationNamePrefix = "_punctuation_";
        }
        std::string customPunctuation = punctuationNamePrefix + layout + std::string(1, (char)charCode);
        std::string punctuation = punctuationNamePrefix + std::string(1, (char)charCode);

        BOOL shouldAutoSelectCandidate = _bpmfReadingBuffer->isValidKey((char)charCode) || _languageModel->hasUnigrams(customPunctuation) || _languageModel->hasUnigrams(punctuation);

        if (!shouldAutoSelectCandidate && (char)charCode >= 'A' && (char)charCode <= 'Z') {
            std::string letter = std::string("_letter_") + std::string(1, (char)charCode);
            if (_languageModel->hasUnigrams(letter)) {
                shouldAutoSelectCandidate = YES;
            }
        }

        if (shouldAutoSelectCandidate) {
            NSUInteger candidateIndex = [gCurrentCandidateController candidateIndexAtKeyLabelIndex:0];
            if (candidateIndex != NSUIntegerMax) {
                [self.delegate keyHandler:self didSelectCandidateAtIndex:candidateIndex candidateController:gCurrentCandidateController];
                [self clear];
                InputStateEmptyIgnoringPreviousState *empty = [[InputStateEmptyIgnoringPreviousState alloc] init];
                stateCallback(empty);
                [self handleInput:input state:empty stateCallback:stateCallback errorCallback:errorCallback];
            }
            return YES;
        }
    }

    errorCallback();
    return YES;
}

- (NSArray<NSString *> *)_candidatesForNumberString:(NSString *)number
{
    if (number.length == 0) {
        return @[];
    }
    NSMutableArray *array = [[NSMutableArray alloc] init];
    NSArray *composedCandidateArray = [NumberInputHelper candidateForNumberString:number];
    [array addObjectsFromArray:composedCandidateArray];
    std::string key = std::string("_number_") + std::string([number UTF8String]);
    if (_languageModel->hasUnigrams(key)) {
        auto unigrams = _languageModel->getUnigrams(key);
        for (auto unigram : unigrams) {
            NSString *candidate = [[NSString alloc] initWithUTF8String:unigram.value().c_str()];
            if (![array containsObject:candidate]) {
                /// Note: Roman numbers may conflict..
                [array addObject:candidate];
            }
        }
    }
    NSArray *components = [NumberInputHelper splitWithNumberString:number];
    NSString *intPart = components[0];
    NSString *decPart = components[1];
    NSString *suzhouNumber = [SuzhouNumbers generateWithIntPart:intPart decPart:decPart unit:@"[單位]" preferInitialVertical:YES];
    [array addObject:suzhouNumber];
    return array;
}


- (NSArray<NSString *> *)_candidatesForIcuTransformString:(NSString *)string
{
    if (string.length == 0) {
        return @[];
    }

    NSArray *transforms = @[
        NSStringTransformLatinToHiragana,
        NSStringTransformLatinToKatakana,
        NSStringTransformLatinToHangul,
        NSStringTransformLatinToThai,
        NSStringTransformLatinToGreek,
        @"Latin-Cyrillic",
        NSStringTransformLatinToArabic,
        NSStringTransformLatinToHebrew,
        @"Latin-Devanagari",
    ];

    NSMutableArray *array = [[NSMutableArray alloc] init];
    for (NSString *transform in transforms) {
        NSString *transformed = [string stringByApplyingTransform:transform reverse:NO];
        if (transformed && ![transformed isEqualToString:string] && ![array containsObject:transformed ]) {
            [array addObject:transformed];
        }
    }

    return array;
}


- (BOOL)_handleNumberState:(InputState *)state
                     input:(KeyHandlerInput *)input
             stateCallback:(void (^)(InputState *))stateCallback
             errorCallback:(void (^)(void))errorCallback;
{
    InputStateNumber *numberState = (InputStateNumber *)state;
    UniChar charCode = input.charCode;
    BOOL cancelKey = (charCode == 27);
    if (cancelKey) {
        InputStateEmpty *empty = [[InputStateEmpty alloc] init];
        stateCallback(empty);
        return YES;
    }
    if ((charCode == 8) || input.isDelete) {
        NSString *number = numberState.number;
        if (number.length > 0) {
            number = [number substringToIndex:number.length - 1];
        } else {
            errorCallback();
            return YES;
        }

        NSArray *candidates = [self _candidatesForNumberString:number];
        InputStateNumber *newState = [[InputStateNumber alloc] initWithNumber:number candidates:candidates];
        stateCallback(newState);
        return YES;
    }

    if (charCode >= '0' && charCode <= '9') {
        if (numberState.number.length > 20) {
            errorCallback();
            return YES;
        }

        NSString *appended = [NSString stringWithFormat:@"%@%c",
            numberState.number,
            charCode];
        NSArray *candidates = [self _candidatesForNumberString:appended];
        InputStateNumber *newState = [[InputStateNumber alloc] initWithNumber:appended candidates:candidates];
        stateCallback(newState);
        return YES;
    } else if (charCode == '.') {
        if ([numberState.number containsString:@"."]) {
            errorCallback();
            return YES;
        }
        if (numberState.number.length == 0 || numberState.number.length > 20) {
            errorCallback();
            return YES;
        }

        NSString *appended = [NSString stringWithFormat:@"%@%c",
            numberState.number,
            charCode];
        NSArray *candidates = [self _candidatesForNumberString:appended];
        InputStateNumber *newState = [[InputStateNumber alloc] initWithNumber:appended candidates:candidates];
        stateCallback(newState);
        return YES;
    }
    return NO;
}

- (BOOL)_handleIcuTansformState:(InputState *)state
                     input:(KeyHandlerInput *)input
             stateCallback:(void (^)(InputState *))stateCallback
             errorCallback:(void (^)(void))errorCallback
{
    InputStateIcuTransform *icuTransformState = (InputStateIcuTransform *)state;
    UniChar charCode = input.charCode;
    BOOL cancelKey = (charCode == 27);
    if (cancelKey) {
        InputStateEmpty *empty = [[InputStateEmpty alloc] init];
        stateCallback(empty);
        return YES;
    }
    if ((charCode == 8) || input.isDelete) {
        NSString *string = icuTransformState.string;
        if (string.length > 0) {
            string = [string substringToIndex:string.length - 1];
        } else {
            errorCallback();
            return YES;
        }

        NSArray *candidates = [self _candidatesForIcuTransformString:string];
        InputStateIcuTransform *newState = [[InputStateIcuTransform alloc] initWithString:string candidates:candidates];
        stateCallback(newState);
        return YES;
    }

    // We are determining whether the input is a candidate selection key. For
    // instance, when a user is inputting "RAMEN", the candidate window may
    // display:
    //
    // - Shift + 1: らねぶ
    // - Shift + 2: ラマン...
    //
    // If the user triggers "Shift + 1" in this context, the method should
    // return NO and defer handling to
    // `_handleCandidateState:input:stateCallback:errorCallback:`.

    if (input.isShiftHold) {
        NSString* match = input.inputTextIgnoringModifiers;
        VTCandidateController *gCurrentCandidateController = [self.delegate candidateControllerForKeyHandler:self];
        NSInteger index = NSNotFound;

        for (NSUInteger j = 0, c = gCurrentCandidateController.keyLabels.count; j < c; j++) {
            VTCandidateKeyLabel *label = gCurrentCandidateController.keyLabels[j];
            if ([match compare:label.key options:NSCaseInsensitiveSearch] == NSOrderedSame) {
                index = j;
                break;
            }
        }
        if (index != NSNotFound) {
            return NO;
        }
    }

    // This handler is expected to process ASCII characters only.
    if (charCode < 128 && isprint(charCode)) {
        if (icuTransformState.string.length > 100) {
            errorCallback();
            return YES;
        }
        NSString *appended = [NSString stringWithFormat:@"%@%c",
                              icuTransformState.string,
                              charCode];
        NSArray *candidates = [self _candidatesForIcuTransformString:appended];
        InputStateIcuTransform *newState = [[InputStateIcuTransform alloc] initWithString:appended candidates:candidates];
        stateCallback(newState);
        return YES;
    }
    return NO;
}

- (BOOL)_handleBig5State:(InputState *)state
                   input:(KeyHandlerInput *)input
           stateCallback:(void (^)(InputState *))stateCallback
           errorCallback:(void (^)(void))errorCallback;
{
    InputStateBig5 *bigs = (InputStateBig5 *)state;
    UniChar charCode = input.charCode;
    BOOL cancelKey = (charCode == 27);
    if (cancelKey) {
        InputStateEmpty *empty = [[InputStateEmpty alloc] init];
        stateCallback(empty);
        return YES;
    }

    if ((charCode == 8) || input.isDelete) {
        NSString *code = bigs.code;
        if (code.length > 0) {
            code = [code substringToIndex:code.length - 1];
        }
        InputStateBig5 *newState = [[InputStateBig5 alloc] initWithCode:code];
        stateCallback(newState);
        return YES;
    }

    if ((charCode >= '0' && charCode <= '9') || (charCode >= 'a' && charCode <= 'f')) {
        NSString *appended = [NSString stringWithFormat:@"%@%c", bigs.code, toupper(charCode)];
        if (appended.length == 4) {
            long big5Code = (long)strtol(appended.UTF8String, NULL, 16);
            char bytes[3] = { 0 };
            bytes[0] = (big5Code >> CHAR_BIT) & 0xff;
            bytes[1] = big5Code & 0xff;
            CFStringRef string = CFStringCreateWithCString(NULL, bytes, kCFStringEncodingBig5_HKSCS_1999);
            if (string == NULL) {
                errorCallback();
                InputStateEmpty *empty = [[InputStateEmpty alloc] init];
                stateCallback(empty);
                return YES;
            }

            InputStateCommitting *committing = [[InputStateCommitting alloc] initWithPoppedText:(__bridge NSString *)string];
            CFRelease(string);
            stateCallback(committing);
            InputStateEmpty *empty = [[InputStateEmpty alloc] init];
            stateCallback(empty);
        } else {
            InputStateBig5 *newState = [[InputStateBig5 alloc] initWithCode:appended];
            stateCallback(newState);
        }
        return YES;
    }

    errorCallback();
    return YES;
}

- (BOOL)handleAssociatedPhraseWithState:(InputStateInputting *)state
                        useVerticalMode:(BOOL)useVerticalMode
                          stateCallback:(void (^)(InputState *))stateCallback
                          errorCallback:(void (^)(void))errorCallback
                          autoTriggered:(BOOL)autoTriggered
                      maxCandidateCount:(size_t)maxCandidateCount
{
    size_t cursor = _grid->cursor();

    // We need to find the node *before* the cursor, so cursor must be >= 1.
    if (cursor < 1) {
        errorCallback();
        return YES;
    }

    // Find the selected node *before* the cursor.
    size_t prefixCursorIndex = cursor - 1;

    size_t endCursorIndex = 0;
    auto nodePtrIt = _latestWalk.findNodeAt(prefixCursorIndex, &endCursorIndex);
    if (nodePtrIt == _latestWalk.nodes.cend() || endCursorIndex == 0) {
        // Shouldn't happen.
        errorCallback();
        return YES;
    }

    // Validate that the value's codepoint count is the same as the number
    // of readings. This is a strict requirement for the associated phrases.
    std::vector<std::string> codepoints = McBopomofo::Split((*nodePtrIt)->value());
    std::vector<std::string> readings = McBopomofo::AssociatedPhrasesV2::SplitReadings((*nodePtrIt)->reading());
    if (codepoints.size() != readings.size()) {
        errorCallback();
        return YES;
    }

    if (endCursorIndex < readings.size()) {
        // Shouldn't happen.
        errorCallback();
        return YES;
    }

    // Try to find the longest associated phrase prefix. Suppose we have
    // a walk A-B-CD-EFGH and the cursor is between EFG and H. Our job is
    // to try the prefixes EFG, EF, and G to see which one yields a list
    // of possible associated phrases.
    //
    //             grid_->cursor()
    //                 |
    //                 v
    //     A-B-C-D-|EFG|H|
    //             ^     ^
    //             |     |
    //             |    endCursorIndex
    //           startCursorIndex
    //
    // In this case, the max prefix length is 3. This works because our
    // association phrases mechanism require that the node's codepoint
    // length and reading length (i.e. the spanning length) must be equal.
    //
    // And say if the prefix "FG" has associated phrases FGPQ, FGRST, and
    // the user later chooses FGRST, we will first override the FG node
    // again, essentially breaking that from E and H (the vertical bar
    // represents the cursor):
    //
    //     A-B-C-D-E'-FG|-H'
    //
    // And then we add the readings for the RST to the grid, and override
    // the grid at the cursor position with the value FGRST (and its
    // corresponding reading) again, so that the process is complete:
    //
    //     A-B-C-D-E'-FGRST|-H'
    //
    // Notice that after breaking FG from EFGH, the values E and H may
    // change due to a new walk, hence the notation E' and H'. We address
    // issue in pinNodeWithAssociatedPhrase() by making sure that the nodes
    // will be overridden with the values E and H.
    size_t startCursorIndex = endCursorIndex - readings.size();
    size_t prefixLength = cursor - startCursorIndex;
    size_t maxPrefixLength = prefixLength;
    for (; prefixLength > 0; --prefixLength) {
        size_t startIndex = maxPrefixLength - prefixLength;
        auto cpBegin = codepoints.cbegin();
        auto cpEnd = codepoints.cbegin();
        std::advance(cpBegin, startIndex);
        std::advance(cpEnd, maxPrefixLength);
        auto cpSlice = std::vector<std::string>(cpBegin, cpEnd);

        auto rdBegin = readings.cbegin();
        auto rdEnd = readings.cbegin();
        std::advance(rdBegin, startIndex);
        std::advance(rdEnd, maxPrefixLength);
        auto rdSlice = std::vector<std::string>(rdBegin, rdEnd);

        std::stringstream value;
        for (const std::string& cp : cpSlice) {
            value << cp;
        }

        NSString *combinedReading = @(McBopomofo::AssociatedPhrasesV2::CombineReadings(rdSlice).c_str());
        NSString *actualValue = @(value.str().c_str());
        BuildAssociatedPhraseParams *params = [[BuildAssociatedPhraseParams alloc] init];
        params.previousState = state;
        params.prefixCursorIndex = prefixCursorIndex;
        params.reading = combinedReading;
        params.value = actualValue;
        params.candidateIndex = 0;
        params.useVerticalMode = useVerticalMode;
        params.autoTriggered = autoTriggered;
        InputState *newState = [self buildAssociatedPhraseStateWithParams:params];
        if (newState) {
            stateCallback(newState);
            return YES;
        }
    }
    if (!autoTriggered) {
        errorCallback();
    }
    return YES;
}

#pragma mark - States Building

- (InputStateInputting *)buildInputtingState
{
    // To construct an Inputting state, we need to first retrieve the entire
    // composing buffer from the current grid, then split the composed string
    // into head and tail, so that we can insert the current reading (if
    // not-empty) between them.
    //
    // We'll also need to compute the UTF-8 cursor index. The idea here is we
    // use a "running" index that will eventually catch the cursor index in the
    // builder. The tricky part is that if the spanning length of the node that
    // the cursor is at does not agree with the actual codepoint count of the
    // node's value, we'll need to move the cursor at the end of the node to
    // avoid confusions.
    size_t runningCursor = 0; // spanning-length-based, like the builder cursor

    std::string composed;
    size_t builderCursor = _grid->cursor();
    size_t composedCursor = 0; // UTF-8 (so "byte") cursor per fcitx5 requirement.
    NSString *tooltip = @"";

    bool bopomofoAnnotationUsed = false;
    bool bopomofoAnnotationHasPUAs = false;
    bool bopomofoAnnotationHasVariants = false;

    for (const auto& node : _latestWalk.nodes) {
        std::string value = node->value();
        size_t composedValueLength = value.length();

        bool nodeHasBopomofoAnnotation = false;
        McBopomofo::VariantAnnotator::CombinedResult nodeAnnotationResult;
        if (!Preferences.bopomofoFontAnnotationSupportEnabled || _inputMode == InputModePlainBopomofo) {
            composed += value;
        } else if (!LanguageModelManager.variantAnnotator->loaded()) {
            composed += value;
        } else {
            size_t cpLen = McBopomofo::CodePointCount(value);
            if (cpLen != node->spanningLength()) {
                composed += value;
            } else {
                std::vector<std::string> characters = McBopomofo::Split(value);
                std::vector<std::string> readings = McBopomofo::AssociatedPhrasesV2::SplitReadings(node->reading());
                if (readings.size() != cpLen) {
                    composed += value;
                } else {
                    nodeAnnotationResult = LanguageModelManager.variantAnnotator->annotate(characters, readings);
                    nodeHasBopomofoAnnotation = true;
                    bopomofoAnnotationUsed = true;
                    bopomofoAnnotationHasPUAs |= nodeAnnotationResult.hasPUACodePoints;
                    bopomofoAnnotationHasVariants |= nodeAnnotationResult.hasVariantSelectors;
                    composed += nodeAnnotationResult.annotatedString;
                    composedValueLength = nodeAnnotationResult.annotatedString.length();
                }
            }
        }

        // No work if runningCursor has already caught up with builderCursor.
        if (runningCursor == builderCursor) {
            continue;
        }
        size_t readingLength = node->spanningLength();

        // Simple case: if the running cursor is behind, add the spanning length.
        if (runningCursor + readingLength <= builderCursor) {
            composedCursor += composedValueLength;
            runningCursor += readingLength;
            continue;
        }

        // The builder cursor is in the middle of the node.
        size_t distance = builderCursor - runningCursor;
        size_t valueCodePointCount = McBopomofo::CodePointCount(value);

        // The actual partial value's code point length is the shorter of the
        // distance and the value's code point count.
        size_t cpLen = std::min(distance, valueCodePointCount);
        std::string actualValue = McBopomofo::SubstringToCodePoints(value, cpLen);

        if (nodeHasBopomofoAnnotation) {
            composedCursor += nodeAnnotationResult.accumulatedStringLength[cpLen];
        } else {
            composedCursor += actualValue.length();
        }
        runningCursor += distance;

        // Create a tooltip to warn the user that their cursor is between two
        // readings (syllables) even if the cursor is not in the middle of a
        // composed string due to its being shorter than the number of readings.
        if (valueCodePointCount != readingLength) {
            // builderCursor is guaranteed to be > 0. If it was 0, we wouldn't even
            // reach here due to runningCursor having already "caught up" with
            // builderCursor. It is also guaranteed to be less than the size of the
            // builder's readings for the same reason: runningCursor would have
            // already caught up.
            const std::string& prevReading = _grid->readings()[builderCursor - 1];
            const std::string& nextReading = _grid->readings()[builderCursor];

            tooltip = [NSString stringWithFormat:NSLocalizedString(@"Cursor is between \"%@\" and \"%@\".", @""),
                @(prevReading.c_str()),
                @(nextReading.c_str())];
        }
    }

    if (bopomofoAnnotationUsed) {
        NSString *annotationTooltip = NSLocalizedString(@"Bopomofo annotation support on", @"");
        if (bopomofoAnnotationHasVariants && bopomofoAnnotationHasPUAs) {
            annotationTooltip = NSLocalizedString(@"Bopomofo annotation: variant selectors and PUA blocks in text", @"");
        } else if (bopomofoAnnotationHasVariants) {
            annotationTooltip = NSLocalizedString(@"Bopomofo annotation: variant selectors in text", @"");
        } else if (bopomofoAnnotationHasPUAs) {
            annotationTooltip = NSLocalizedString(@"Bopomofo annotation: PUA blocks in text", @"");
        }

        if ([tooltip length] > 0) {
            tooltip = [NSString stringWithFormat:@"%@ / %@", tooltip, annotationTooltip];
        } else {
            tooltip = annotationTooltip;
        }
    }

    std::string headStr = composed.substr(0, composedCursor);
    std::string tailStr = composed.substr(composedCursor, composed.length() - composedCursor);

    NSString *head = @(headStr.c_str());
    NSString *reading = @(_bpmfReadingBuffer->composedString().c_str());
    NSString *tail = @(tailStr.c_str());
    NSString *composedText = [head stringByAppendingString:[reading stringByAppendingString:tail]];
    NSInteger cursorIndex = head.length + reading.length;
    InputStateInputting *newState = [[InputStateInputting alloc] initWithComposingBuffer:composedText cursorIndex:cursorIndex];

    // Suggest the rest of a common sentence when typing at the end.
    _sentenceCompletion = nil;
    if (_inputMode == InputModeBopomofo && tooltip.length == 0 && reading.length == 0 && tail.length == 0 && builderCursor == _grid->length()) {
        NSString *completion = [CommonSentences completionForTypedText:head];
        if (completion.length) {
            _sentenceCompletion = completion;
            tooltip = [NSString stringWithFormat:NSLocalizedString(@"Tab: %@", @""), completion];
        }
    }
    newState.tooltip = tooltip;
    return newState;
}

- (void)_walk
{
    _latestWalk = _grid->walk();
}

- (InputStateChoosingCandidate *)_buildCandidateStateFromInputtingState:(InputStateInputting *)inputting useVerticalMode:(BOOL)useVerticalMode
{
    auto candidates = _grid->candidatesAt(self.actualCandidateCursorIndex);

    std::unordered_map<std::string, size_t> valueCountMap;
    for (const auto& c : candidates) {
        ++valueCountMap[c.value];
    }

    NSMutableArray *candidatesArray = [[NSMutableArray alloc] init];
    for (const auto& c : candidates) {
        std::string displayText = c.value;
        // A symbol may appear more than once in the symbol table, and its
        // reading is not meant to be shown.
        bool isSymbol = c.reading.rfind("_", 0) == 0;
        if (valueCountMap[displayText] > 1 && !isSymbol) {
            displayText += " (";
            std::string reading = c.reading;
            std::replace(reading.begin(), reading.end(), '-', ' ');
            displayText += reading;
            displayText += ")";
        }

        NSString *r = @(c.reading.c_str());
        NSString *v = @(c.value.c_str());
        NSString *rv = @(c.rawValue.c_str());
        NSString *dt = @(displayText.c_str());

        InputStateCandidate *candidate = [[InputStateCandidate alloc] initWithReading:r value:v displayText:dt rawValue:rv];
        [candidatesArray addObject:candidate];
    }

    InputStateChoosingCandidate *state = [[InputStateChoosingCandidate alloc] initWithComposingBuffer:inputting.composingBuffer cursorIndex:inputting.cursorIndex candidates:candidatesArray useVerticalMode:useVerticalMode];
    return state;
}

- (size_t)computeActualCursorIndex:(size_t)cursor
{
    // If the cursor is at the end, always return cursor - 1. Even though
    // ReadingGrid already handles this edge case, we want to use this value
    // consistently. UserOverrideModel also requires the cursor to be this
    // correct value.
    if (cursor == _grid->length() && cursor > 0) {
        return cursor - 1;
    }

    // ReadingGrid already makes the assumption that the cursor is always *at*
    // the reading location, and when selectPhraseAfterCursorAsCandidate is true
    // we don't need to do anything. Rather, it's when the flag is false (the
    // default value), that we want to decrement the cursor by one.
    if (!Preferences.selectPhraseAfterCursorAsCandidate && cursor > 0) {
        return cursor - 1;
    }

    return cursor;
}

- (NSInteger)actualCandidateCursorIndex
{
    return [self computeActualCursorIndex:_grid->cursor()];
}

- (NSInteger)cursorIndex
{
    size_t cursor = _grid->cursor();
    return cursor;
}

- (NSArray *)_currentReadings
{
    NSMutableArray *readingsArray = [[NSMutableArray alloc] init];
    std::vector<std::string> v = _grid->readings();
    for (const auto& reading : _grid->readings()) {
        [readingsArray addObject:@(reading.c_str())];
    }
    return readingsArray;
}

- (nullable InputState *)buildAssociatedPhrasePlainStateWithReading:(NSString *)reading
                                                              value:(NSString *)value
                                                    useVerticalMode:(BOOL)useVerticalMode;
{
    // Check if we need to convert the value back to TC.
    NSString *actualValue = value;
    BOOL scToTc = Preferences.chineseConversionEnabled && Preferences.chineseConversionStyle == ChineseConversionStyleModel;
    if (scToTc) {
        actualValue = [[OpenCCBridge sharedInstance] convertToTraditional:value];
    }

    std::string cppValue(actualValue.UTF8String);
    std::vector<std::string> readings = McBopomofo::AssociatedPhrasesV2::SplitReadings(std::string(reading.UTF8String));

    std::vector<McBopomofo::AssociatedPhrasesV2::Phrase> phrases = _languageModel->findAssociatedPhrasesV2(cppValue, readings);
    if (!phrases.empty()) {
        NSMutableArray<InputStateCandidate *> *array = [NSMutableArray array];
        for (const auto& phrase : phrases) {
            // AssociatedPhrasesV2::Phrase's value *contains* the prefix, hence this.
            std::string valueWithoutPrefix = phrase.value.substr(cppValue.length());

            // Ditto for reading; so we need to skip the prefix's readings.
            auto readingIter = phrase.readings.cbegin();
            for (auto ri = readings.cbegin(), re = readings.cend(); ri != re && readingIter != phrase.readings.cend(); ++ri) {
                ++readingIter;
                if (readingIter == phrase.readings.cend()) {
                    // Shouldn't happen; mark this as an invalid phrase.
                    continue;
                }
            }
            std::vector<std::string> readingsWithoutPrefix { readingIter, phrase.readings.cend() };
            std::string combinedReading = McBopomofo::AssociatedPhrasesV2::CombineReadings(readingsWithoutPrefix);

            NSString *candidateReading = @(combinedReading.c_str());
            NSString *candidateValue = @(valueWithoutPrefix.c_str());
            InputStateCandidate *candidate = [[InputStateCandidate alloc] initWithReading:candidateReading value:candidateValue displayText:candidateValue rawValue:candidateValue];
            [array addObject:candidate];
        }
        InputStateAssociatedPhrasesPlain *associatedPhrases = [[InputStateAssociatedPhrasesPlain alloc] initWithCandidates:array useVerticalMode:useVerticalMode];
        return associatedPhrases;
    }
    return nil;
}

- (nullable InputState *)buildAssociatedPhraseStateWithParams:(BuildAssociatedPhraseParams *)params
{
    BOOL scToTc = Preferences.chineseConversionEnabled && Preferences.chineseConversionStyle == ChineseConversionStyleModel;

    std::vector<std::string> splitReadings = McBopomofo::AssociatedPhrasesV2::SplitReadings(std::string(params.reading.UTF8String));
    NSString *actualValue = params.value;
    if (scToTc) {
        // The data is in Traditional Chinese, and so if ChineseConversionStyleModel is enabled, we need to convert the prefix back.
        actualValue = [[OpenCCBridge sharedInstance] convertToTraditional:actualValue];
    }
    std::string prefixValue(actualValue.UTF8String);
    std::vector<McBopomofo::AssociatedPhrasesV2::Phrase> phrases = _languageModel->findAssociatedPhrasesV2(prefixValue, splitReadings);

    if (phrases.empty()) {
        return nil;
    }

    NSMutableArray<InputStateCandidate *> *array = [NSMutableArray array];
    for (const auto& phrase : phrases) {
        std::string combinedReading = McBopomofo::AssociatedPhrasesV2::CombineReadings(phrase.readings);
        NSString *candidateReading = @(combinedReading.c_str());
        NSString *candidateValue = @(phrase.value.c_str());

        // Display text chops the prefix.
        std::string valueWithoutPrefix = phrase.value.substr(prefixValue.length());
        NSString *displayText = @(valueWithoutPrefix.c_str());

        // Follow the logic of ChineseConversionStyleModel, if enabled.
        if (scToTc) {
            candidateValue = [[OpenCCBridge sharedInstance] convertToSimplified:candidateValue];
            displayText = [[OpenCCBridge sharedInstance] convertToSimplified:displayText];
        }

        InputStateCandidate *candidate = [[InputStateCandidate alloc] initWithReading:candidateReading value:candidateValue displayText:displayText rawValue:candidateValue];
        [array addObject:candidate];
    }
    InputStateAssociatedPhrases *associatedPhrases = [[InputStateAssociatedPhrases alloc] initWithPreviousState:params.previousState prefixCursorIndex:params.prefixCursorIndex prefixReading:params.reading prefixValue:params.value selectedIndex:params.candidateIndex candidates:array useVerticalMode:params.useVerticalMode autoTriggered:params.autoTriggered];
    return associatedPhrases;
}

- (NSArray<NSString *> *)collectUserFileIssues
{
    NSMutableArray<NSString *> *array = [NSMutableArray array];

    std::vector<McBopomofo::McBopomofoLM::UserFileIssue> issues = _languageModel->getUserFileIssues();
    for (const auto& issue : issues) {
        NSMutableString *msg = [NSMutableString string];

        switch (issue.fileType) {
        case McBopomofo::McBopomofoLM::UserFileType::USER_PHRASES:
            [msg appendString:NSLocalizedString(@"User phrase file", "")];
            break;
        case McBopomofo::McBopomofoLM::UserFileType::EXCLUDED_PHRASES:
            [msg appendString:NSLocalizedString(@"Excluded phrase file", "")];
            break;
        case McBopomofo::McBopomofoLM::UserFileType::PHRASE_REPLACEMENT_MAP:
            [msg appendString:NSLocalizedString(@"Phrase replacement file", "")];
            break;
        default:
            // Shouldn't happen, and so the string is not localized.
            [msg appendString:@"Unknown user file"];
            break;
        }

        [msg appendFormat:@" (%@) ", [NSString stringWithUTF8String:issue.path.filename().c_str()]];
        [msg appendFormat:NSLocalizedString(@"line %lu: ", ""), issue.lineNumber];

        switch (issue.issueType) {
        case McBopomofo::McBopomofoLM::IssueType::MISSING_SECOND_COLUMN:
            [msg appendString:NSLocalizedString(@"Only one column was found.", "")];
            break;
        case McBopomofo::McBopomofoLM::IssueType::NULL_CHARACTER_IN_TEXT:
            [msg appendString:NSLocalizedString(@"Illegal NULL character was found.", "")];
            break;
        case McBopomofo::McBopomofoLM::IssueType::NO_ISSUE:
        default:
            // Shouldn't happen, and so the string is not localized.
            [msg appendString:@"Unknown issue."];
            break;
        }

        [array addObject:msg];
    }

    return array;
}

- (InputStateInputting *)_inputtingStateWithMarkingStateUnsupportedTooltip:(InputStateInputting *)state
{
    InputStateInputting *updatedState = [[InputStateInputting alloc] initWithComposingBuffer:state.composingBuffer cursorIndex:state.cursorIndex];
    updatedState.tooltip = NSLocalizedString(@"Cannot add new phrases when Bopomofo annotation is on", @"");
    return updatedState;
}

@end

@implementation BuildAssociatedPhraseParams
@synthesize previousState;
@synthesize prefixCursorIndex;
@synthesize reading;
@synthesize value;
@synthesize candidateIndex;
@synthesize useVerticalMode;
@synthesize autoTriggered;
@end
