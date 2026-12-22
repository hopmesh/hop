#!/usr/bin/env python3
"""Keep the React Native bridge identical on all three sides it is written on.

sdk/react-native/CLAUDE.md states the rule in prose: "Change one, change all three, or a call
silently no-ops on one platform." Nothing enforced it. This does.

The JS layer is unit-tested against a FAKE native module, so a method that exists in the TypeScript
contract and is missing from a real platform still passes every test in the package. The failure only
appears in a consuming app, on one platform, as a call that resolves undefined.

Three surfaces have to agree:

  src/native.ts                 HopNativeModule, the declared contract and the source of truth
  ios/HopMesh.swift             the @objc implementations
  ios/HopMesh.m                 the RCT_EXTERN_METHOD declarations that expose them to JS
  android/.../HopMeshModule.kt  the @ReactMethod implementations

iOS needs both files because they fail differently. A Swift @objc func with no matching
RCT_EXTERN_METHOD is invisible to JS; an RCT_EXTERN_METHOD with no Swift func is an unrecognized
selector at call time. Worse, both can exist while their SELECTORS disagree, which compiles cleanly
and throws only when the method is actually called, so the selector is compared, not just the name.
"""

import re
from pathlib import Path

PKG = "sdk/react-native"
NATIVE_TS = f"{PKG}/src/native.ts"
TYPES_TS = f"{PKG}/src/types.ts"
SWIFT = f"{PKG}/ios/HopMesh.swift"
OBJC = f"{PKG}/ios/HopMesh.m"
KOTLIN = f"{PKG}/android/src/main/java/sh/hopme/reactnative/HopMeshModule.kt"

# addListener/removeListeners are the RCTEventEmitter event-subscription pair. On iOS they are
# INHERITED from RCTEventEmitter, so declaring them in Swift or ObjC would override the base class;
# on Android there is no such base class and React Native requires the module to define them itself.
# So their asymmetry is correct, and exempting them is not a hole: they are still required in the
# contract and on Android, and still forbidden on iOS, which is asserted below.
EVENT_EMITTER_PAIR = ("addListener", "removeListeners")


class BridgeLockstepError(RuntimeError):
    pass


def read(root, relative):
    path = root / relative
    if not path.is_file():
        raise BridgeLockstepError(f"missing bridge file: {relative}")
    return path.read_text(encoding="utf-8")


def without_comments(text):
    """Remove line and block comments without treating markers in string literals as comments."""
    pattern = re.compile(r'''("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`|//[^\n]*|/\*[\s\S]*?\*/)''')

    def replace(match):
        value = match.group(0)
        if value.startswith("//") or value.startswith("/*"):
            return re.sub(r"[^\n]", " ", value)
        return value

    return pattern.sub(replace, text)


def contract_methods(text):
    """Method names declared on the HopNativeModule interface."""
    match = re.search(r"HopNativeModule\s*\{(.*?)\n\}", text, re.S)
    if not match:
        raise BridgeLockstepError(f"{NATIVE_TS}: HopNativeModule interface not found")
    names = []
    for name in re.findall(r"^\s{2}([A-Za-z][A-Za-z0-9_]*)\s*[(:<]", match.group(1), re.M):
        if name not in names:
            names.append(name)
    if not names:
        raise BridgeLockstepError(f"{NATIVE_TS}: HopNativeModule declares no methods")
    return names


def swift_selectors(text):
    """{func name: objc selector} for every @objc func."""
    found = {}
    for selector, name in re.findall(
        r"@objc(?:\(([^)]*)\))?\s+func\s+([A-Za-z][A-Za-z0-9_]*)", text
    ):
        found[name] = selector.strip() if selector.strip() else name
    return found


def objc_selectors(text):
    """{base name: selector} reconstructed from each RCT_EXTERN_METHOD declaration.

    RCT_EXTERN_METHOD(createEphemeral:(RCTPromiseResolveBlock)resolve
                      rejecter:(RCTPromiseRejectBlock)reject)
    declares the selector createEphemeral:rejecter:. Every argument label is a `label:(Type)` pair,
    so the labels in order, colon-joined, are the selector.
    """
    found = {}
    for match in re.finditer(r"RCT_EXTERN_METHOD\s*\(", text):
        depth = 1
        start = match.end()
        end = start
        while end < len(text) and depth:
            if text[end] == "(":
                depth += 1
            elif text[end] == ")":
                depth -= 1
            end += 1
        if depth:
            raise BridgeLockstepError(f"{OBJC}: unterminated RCT_EXTERN_METHOD")
        body = text[start:end - 1]
        labels = re.findall(r"([A-Za-z_][A-Za-z0-9_]*)\s*:\s*\(", body)
        if not labels:
            bare = body.strip().split(":")[0].strip()
            if bare:
                found[bare] = bare
            continue
        found[labels[0]] = ":".join(labels) + ":"
    return found


# An Objective-C argument type as written in RCT_EXTERN_METHOD, and the Swift parameter types that
# take the same value from the bridge. React Native converts each JS argument by the Objective-C
# type, so a mismatch compiles and links, and then hands Swift a value read from the wrong register.
# A type missing from this table is reported, so a new one is added on purpose.
OBJC_TO_SWIFT = {
    "NSInteger": ("Int",),
    "double": ("Double",),
    "BOOL": ("Bool",),
    "NSString *": ("String",),
    "NSString * _Nullable": ("String?",),
    "NSArray *": ("[String]",),
    "RCTPromiseResolveBlock": ("RCTPromiseResolveBlock",),
    "RCTPromiseRejectBlock": ("RCTPromiseRejectBlock",),
}


def objc_argument_types(text):
    """{base name: [argument type, ...]} as written in each RCT_EXTERN_METHOD declaration."""
    found = {}
    for body in re.findall(r"RCT_EXTERN_METHOD\s*\(((?:[^()]|\([^()]*\))*)\)", text):
        pairs = re.findall(r"([A-Za-z_][A-Za-z0-9_]*)\s*:\s*\(([^()]*)\)", body)
        if pairs:
            found[pairs[0][0]] = [" ".join(kind.split()) for _, kind in pairs]
    return found


def swift_parameter_types(text):
    """{func name: [parameter type, ...]} for every @objc func, without @escaping."""
    found = {}
    for match in re.finditer(r"@objc(?:\([^)]*\))?\s+func\s+([A-Za-z][A-Za-z0-9_]*)\s*\(", text):
        depth = 1
        end = match.end()
        while end < len(text) and depth:
            depth += {"(": 1, ")": -1}.get(text[end], 0)
            end += 1
        if depth:
            raise BridgeLockstepError(f"{SWIFT}: unterminated parameter list for {match.group(1)}")
        parameters, nesting, current = [], 0, ""
        for character in text[match.end():end - 1]:
            nesting += {"(": 1, "[": 1, "<": 1, ")": -1, "]": -1, ">": -1}.get(character, 0)
            if character == "," and nesting == 0:
                parameters.append(current)
                current = ""
            else:
                current += character
        if current.strip():
            parameters.append(current)
        found[match.group(1)] = [
            " ".join(parameter.split(":", 1)[1].split("=", 1)[0].replace("@escaping", "").split())
            for parameter in parameters
            if ":" in parameter
        ]
    return found


def kotlin_methods(text):
    return sorted(
        set(
            re.findall(
                r"@ReactMethod[^\n]*\n(?:\s*@[^\n]*\n)*\s*fun\s+([A-Za-z][A-Za-z0-9_]*)", text
            )
        )
    )


def bearer_names(text, path):
    match = re.search(r"HOP_BEARERS\s*=\s*(?:listOf\()?\[?([^\]\n)]*)", text)
    if not match:
        raise BridgeLockstepError(f"{path}: HOP_BEARERS list not found")
    return re.findall(r'["\']([^"\']+)["\']', match.group(1))


def check(root):
    root = Path(root)
    contract = contract_methods(without_comments(read(root, NATIVE_TS)))
    swift_text = without_comments(read(root, SWIFT))
    kotlin_text = without_comments(read(root, KOTLIN))
    swift = swift_selectors(swift_text)
    objc_text = without_comments(read(root, OBJC))
    objc = objc_selectors(objc_text)
    kotlin = kotlin_methods(kotlin_text)

    problems = []
    expected = ["ble", "lan", "relay", "lora"]
    for path, text in ((TYPES_TS, without_comments(read(root, TYPES_TS))), (SWIFT, swift_text), (KOTLIN, kotlin_text)):
        names = bearer_names(text, path)
        if names != expected:
            problems.append(f"{path}: HOP_BEARERS mismatch: {names} != {expected}")
    for path, text in ((SWIFT, swift_text), (KOTLIN, kotlin_text)):
        for bearer in ("BleBearer", "LanBearer", "MeshtasticBearer"):
            if not re.search(rf"\b{bearer}\s*\(", text):
                problems.append(f"{path}: {bearer} is not constructed")

    for name in contract:
        if name in EVENT_EMITTER_PAIR:
            # Required on Android, and must NOT be redeclared on iOS.
            if name not in kotlin:
                problems.append(f"{name}: declared in the contract but missing from the Android module")
            if name in swift:
                problems.append(
                    f"{name}: declared in ios/HopMesh.swift, but it is inherited from RCTEventEmitter "
                    f"and redeclaring it overrides the base class"
                )
            continue
        if name not in swift:
            problems.append(f"{name}: in the contract, missing from ios/HopMesh.swift")
        if name not in objc:
            problems.append(f"{name}: in the contract, missing from ios/HopMesh.m (invisible to JS)")
        if name not in kotlin:
            problems.append(f"{name}: in the contract, missing from the Android module")

    # Drift the other way: a platform method nobody declared is dead weight at best, and at worst a
    # surface the contract does not describe.
    for name in sorted(swift):
        if name not in contract:
            problems.append(f"{name}: implemented in ios/HopMesh.swift but absent from the contract")
    for name in sorted(objc):
        if name not in contract:
            problems.append(f"{name}: declared in ios/HopMesh.m but absent from the contract")
    for name in kotlin:
        if name not in contract:
            problems.append(f"{name}: implemented in the Android module but absent from the contract")

    # Selector equality. Both sides can exist and still disagree, which compiles and then throws
    # "unrecognized selector" the first time JS calls it.
    for name in sorted(set(swift) & set(objc)):
        if swift[name] != objc[name]:
            problems.append(
                f"{name}: selector mismatch, ios/HopMesh.swift declares @objc({swift[name]}) "
                f"but ios/HopMesh.m declares {objc[name]}"
            )

    # Argument types. The selector can agree while one argument does not: an integer declared in
    # HopMesh.m for a Swift Double is converted as an integer and read by Swift as a double.
    objc_types = objc_argument_types(objc_text)
    swift_types = swift_parameter_types(swift_text)
    for name in sorted(set(objc_types) & set(swift_types)):
        declared, taken = objc_types[name], swift_types[name]
        if len(declared) != len(taken):
            problems.append(
                f"{name}: ios/HopMesh.m declares {len(declared)} arguments "
                f"but ios/HopMesh.swift takes {len(taken)}"
            )
            continue
        for position, (kind, parameter) in enumerate(zip(declared, taken), start=1):
            if parameter not in OBJC_TO_SWIFT.get(kind, ()):
                problems.append(
                    f"{name}: argument {position} is ({kind}) in ios/HopMesh.m "
                    f"but {parameter} in ios/HopMesh.swift"
                )

    if problems:
        raise BridgeLockstepError("\n  - " + "\n  - ".join(problems))

    bridged = [n for n in contract if n not in EVENT_EMITTER_PAIR]
    print(
        f"rn bridge lockstep OK: {len(bridged)} bridged methods agree across the contract, "
        f"Swift, ObjC and Kotlin, selectors and iOS argument types included"
    )


if __name__ == "__main__":
    import sys

    # An explicit root lets the self-test point the guard at a sandbox holding a deliberately broken
    # copy of the bridge. Without it the guard could only ever be run against the real tree, and a
    # guard you cannot aim at a known-bad input is a guard you cannot prove.
    default_root = Path(__file__).resolve().parent.parent
    try:
        check(Path(sys.argv[1]) if len(sys.argv) > 1 else default_root)
    except (BridgeLockstepError, OSError) as error:
        raise SystemExit(f"::error::rn bridge lockstep failed: {error}") from error
