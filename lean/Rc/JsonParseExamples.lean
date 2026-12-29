import Rc.JsonParse
/-!
# Examples for `Rc.JsonParse` (kept separate so `JsonParse.lean` stays < 300 lines)
Proofs use equation-lemma `simp` unfolding rather than `rfl`/`decide`:
kernel defeq does not reduce the mutual `brecOn` parser definitions in
reasonable time even on these tiny inputs.
-/
namespace Rc.JsonParse
theorem parse_example : parseJson "{\"a\":[1,true,null]}" = some (Value.objectV [("a", Value.arrayV [Value.numV "1", Value.boolV true, Value.nullV])]) := by
  simp [parseJson, parseValue, parseArraySeq, parseObjectSeq, parseScalar, parseString, parseStringAux, parseNumber, parseHex4, validNumber, validUnsigned, validFracExp, validExp, validExpSign, validDigitsAll, takeWhileP, isNumChar, isDigit, isDigitNonZero, expectLit, skipWs, isWs, hexVal]
theorem reject_missing_value : parseJson "{\"a\":}" = none := by
  simp [parseJson, parseValue, parseArraySeq, parseObjectSeq, parseScalar, parseString, parseStringAux, parseNumber, parseHex4, validNumber, validUnsigned, validFracExp, validExp, validExpSign, validDigitsAll, takeWhileP, isNumChar, isDigit, isDigitNonZero, expectLit, skipWs, isWs, hexVal]
theorem reject_trailing_comma : parseJson "[1,]" = none := by
  simp [parseJson, parseValue, parseArraySeq, parseObjectSeq, parseScalar, parseString, parseStringAux, parseNumber, parseHex4, validNumber, validUnsigned, validFracExp, validExp, validExpSign, validDigitsAll, takeWhileP, isNumChar, isDigit, isDigitNonZero, expectLit, skipWs, isWs, hexVal]
theorem reject_unescaped_control : parseJson "\"a\tb\"" = none := by
  simp [parseJson, parseValue, parseArraySeq, parseObjectSeq, parseScalar, parseString, parseStringAux, parseNumber, parseHex4, validNumber, validUnsigned, validFracExp, validExp, validExpSign, validDigitsAll, takeWhileP, isNumChar, isDigit, isDigitNonZero, expectLit, skipWs, isWs, hexVal]
theorem unicode_escape_example : parseJson "\"\\u0041\"" = some (Value.stringV "A") := by
  simp [parseJson, parseValue, parseArraySeq, parseObjectSeq, parseScalar, parseString, parseStringAux, parseNumber, parseHex4, validNumber, validUnsigned, validFracExp, validExp, validExpSign, validDigitsAll, takeWhileP, isNumChar, isDigit, isDigitNonZero, expectLit, skipWs, isWs, hexVal]
theorem reject_surrogate_escape : parseJson "\"\\uD800\"" = none := by
  simp [parseJson, parseValue, parseArraySeq, parseObjectSeq, parseScalar, parseString, parseStringAux, parseNumber, parseHex4, validNumber, validUnsigned, validFracExp, validExp, validExpSign, validDigitsAll, takeWhileP, isNumChar, isDigit, isDigitNonZero, expectLit, skipWs, isWs, hexVal]
theorem number_raw_example : parseJson "-12.5e+2" = some (Value.numV "-12.5e+2") := by
  simp [parseJson, parseValue, parseArraySeq, parseObjectSeq, parseScalar, parseString, parseStringAux, parseNumber, parseHex4, validNumber, validUnsigned, validFracExp, validExp, validExpSign, validDigitsAll, takeWhileP, isNumChar, isDigit, isDigitNonZero, expectLit, skipWs, isWs, hexVal]
/-- Duplicate keys: `objLookup` returns the first occurrence. -/
theorem objLookup_dup_example : objLookup [("a", Value.numV "1"), ("a", Value.numV "2")] "a" = some (Value.numV "1") := rfl
end Rc.JsonParse
