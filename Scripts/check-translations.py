#!/usr/bin/env python3
"""Checks the translations in the string catalogs.

    check-translations.py [--language de] [catalog ...]

Without a catalog it checks both catalogs of Carnelian. Prints one line per
finding, then the number of findings per language. A language that has no entry
at all in a catalog gets one line with the number of missing strings.
A hint is printed, but it is no finding: somebody should look, and it may be right.
Exit code 0: clean. 1: findings. 2: a catalog could not be read.
"""

import argparse
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple

REPOSITORY = Path(__file__).resolve().parent.parent
CATALOGS = [
    REPOSITORY / "Carnelian" / "Localizable.xcstrings",
    REPOSITORY / "Carnelian" / "InfoPlist.xcstrings",
]


@dataclass(frozen=True)
class Word:
    """Stays English wherever it stands in a text.

    `english` finds it in the English text, `kept` has to be found in the translation.
    """

    name: str
    english: str
    kept: str


@dataclass(frozen=True)
class Label:
    """A string that is nothing but the term. Its translation equals the English text."""

    key: str


def word(name: str, pattern: str) -> Word:
    # No word boundary in the translation: "Peers", "peerů", "Setup-Key-Liste" and
    # "Setup Keyが" are all fine. The price is that a term hidden in a longer word passes.
    return Word(name, rf"(?i)\b(?:{pattern})", rf"(?i){pattern}")


def name(text: str) -> Word:
    # A capital in the middle of a sentence marks the name. "All ports" and "Users not
    # loaded" are ordinary words. The translation has to keep the capital and may add an
    # ending with a hyphen or an apostrophe, so that "Alle" does not pass for "All".
    return Word(text, rf"(?<=[\w,] ){text}\b", rf"(?<![A-Za-z]){text}(?![a-z])")


# Left out on purpose: "user", "group", "rule", "source", "destination" and "access token"
# are ordinary words in a sentence and get translated. "Key" alone is too short to check.
TERMS_THAT_STAY_ENGLISH = [
    word("NetBird", r"NetBird"),
    word("Carnelian", r"Carnelian"),
    word("Peer", r"peer"),
    word("Setup Key", r"setup[\s-]?key"),
    # Both forms, because languages build their own plural from either.
    word("Policy", r"polic(?:y|ies)"),
    word("Posture Check", r"posture[\s-]?check"),
    # The French "ressource" has an s more and does not count. It is a translation, and the term stays English.
    word("Resource", r"resource"),
    word("Service User", r"service[\s-]?user"),
    name("All"),
    name("Users"),
    Word("Access Tokens", r"\bAccess Tokens\b", r"Access Tokens"),
    Label("Account"),
    Label("Admin"),
    Label("Auditor"),
    Label("Exit node"),
    Label("Groups"),
    Label("Network Admin"),
    Label("Network resource"),
    Label("Networking"),
    Label("One-off"),
    Label("Owner"),
    Label("Peer"),
    Label("Peers"),
    Label("Policies"),
    Label("Policy"),
    Label("Posture checks"),
    Label("Reusable"),
    Label("Role User"),
    Label("Service Users"),
    Label("Setup Keys"),
    Label("Users"),
]

# A text with several words that is the same as in English was most likely forgotten. These may
# be the same in the language that stands next to them. Labels and terms are in the list above.
# Single words are never reported, there are too many such as "Name", "System" and "Port".
MAY_BE_THE_SAME_AS_IN_ENGLISH = {
    ("fr", "Sources: %@. Destinations: %@."),
}
# Names and technical terms that are no words of a language.
TECHNICAL = re.compile(
    r"\b(?:SSH|DNS|TCP|UDP|ICMP|IPv[46]|IP|SHA-256|HTTPS?|ID|URL|VPN|iCloud|iPhone|iPad|iOS"
    r"|Face ID|Touch ID)\b"
)

# Many languages leave out the subject of a second sentence. So these names may be there once
# where the English text has them twice.
NOT_COUNTED = {"NetBird", "Carnelian"}

# The forms a language needs for whole numbers, after CLDR. "other" is always in the list,
# because the system falls back to it, even where CLDR has it for fractions only. Czech and
# Slovak have "many" for fractions only, so it is not in theirs.
ONE_OTHER = ("one", "other")
# "many" is for exact millions here.
ONE_MANY_OTHER = ("one", "many", "other")
ONE_FEW_OTHER = ("one", "few", "other")
ONE_FEW_MANY_OTHER = ("one", "few", "many", "other")
LANGUAGES: Dict[str, Tuple[str, ...]] = {
    "en": ONE_OTHER,
    "cs": ONE_FEW_OTHER,
    "da": ONE_OTHER,
    "de": ONE_OTHER,
    "el": ONE_OTHER,
    "es": ONE_MANY_OTHER,
    "fi": ONE_OTHER,
    "fr": ONE_MANY_OTHER,
    "hr": ONE_FEW_OTHER,
    "hu": ONE_OTHER,
    "it": ONE_MANY_OTHER,
    "ja": ("other",),
    "ko": ("other",),
    "nb": ONE_OTHER,
    "nl": ONE_OTHER,
    "pl": ONE_FEW_MANY_OTHER,
    "pt-BR": ONE_MANY_OTHER,
    "pt-PT": ONE_MANY_OTHER,
    "ro": ONE_FEW_OTHER,
    "ru": ONE_FEW_MANY_OTHER,
    "sk": ONE_FEW_OTHER,
    "sv": ONE_OTHER,
    "tr": ONE_OTHER,
    "uk": ONE_FEW_MANY_OTHER,
    "zh-Hans": ("other",),
    "zh-Hant": ("other",),
}

# Here "one" also counts for 0 (French, Brazilian Portuguese) or for 21, 31 and so on.
# Everywhere else it is the number 1 alone, and the text may say "a day" without the number.
ONE_IS_SEVERAL_NUMBERS = {"fr", "hr", "pt-BR", "ru", "uk"}

EM_DASH = "\u2014"

PLACEHOLDER = re.compile(
    r"%%"
    r"|%(?:(?P<number>\d+)\$)?"
    r"(?:#@(?P<substitution>[^@]+)@"
    # No space flag, or "100 % of it" would count as an octal number.
    r"|(?P<kind>[-+#0']*\d*(?:\.\d+)?(?:hh|h|ll|l|q|L|z|t|j)?[@dDiuUxXoOfFeEgGaAcCsSp]))"
)
ARGUMENT = re.compile(r"%arg\b")
INTEGER = re.compile(r"[diuxXoDUO]$")


@dataclass(frozen=True)
class Finding:
    language: str
    catalog: str
    key: str
    kind: str
    detail: str
    form: str = ""
    count: int = 1

    def line(self) -> str:
        where = f" [{self.form}]" if self.form else ""
        what = f'"{one_line(self.key)}"{where}: ' if self.key else ""
        return f"{self.language}: {self.catalog}: {what}{self.detail}"


@dataclass(frozen=True)
class Leaf:
    """One text, with the device, plural form and substitution it belongs to."""

    value: str
    state: str
    device: str = ""
    plural: str = ""
    substitution: str = ""

    @property
    def form(self) -> str:
        return ", ".join(part for part in (self.device, self.substitution, self.plural) if part)


@dataclass
class PluralGroup:
    device: str
    substitution: str
    forms: List[str]


class Localization:
    """All texts of one string in one language."""

    def __init__(self, data: dict):
        self.leaves: List[Leaf] = []
        self.plurals: List[PluralGroup] = []
        self.devices: List[str] = []
        self.substitutions: Dict[str, dict] = data.get("substitutions", {})
        self._read(data, "", "", "")
        for name_, content in self.substitutions.items():
            self._read(content, "", "", name_)

    def _read(self, data: dict, device: str, plural: str, substitution: str) -> None:
        if "stringUnit" in data:
            unit = data["stringUnit"]
            self.leaves.append(
                Leaf(
                    unit.get("value") or "", unit.get("state", ""), device, plural, substitution
                )
            )
        variations = data.get("variations", {})
        for name_, content in variations.get("device", {}).items():
            self.devices.append(name_)
            self._read(content, name_, plural, substitution)
        if "plural" in variations:
            forms = variations["plural"]
            self.plurals.append(PluralGroup(device, substitution, list(forms)))
            for name_, content in forms.items():
                self._read(content, device, name_, substitution)

    def reference(self, leaf: Leaf) -> Optional[Leaf]:
        """The text here that says the same as `leaf` of another language."""
        main = [own for own in self.leaves if not own.substitution]
        for device in (leaf.device, "other"):
            same = [own for own in main if own.device == device]
            if same:
                main = same
                break
        for plural in (leaf.plural, "other"):
            for own in main:
                if own.plural == plural:
                    return own
        return main[-1] if main else None


def one_line(text: str) -> str:
    return text.replace("\n", "\\n")


@dataclass
class Arguments:
    """The arguments a text uses, by their position."""

    kinds: Dict[int, str]
    problems: List[str]
    used: List[str]
    # A kind of placeholder that is there several times without numbers.
    ambiguous: str = ""


def arguments(text: str, localization: Localization) -> Arguments:
    found = Arguments({}, [], [])
    following = 0
    numbered = plain = False
    plain_kinds: List[str] = []
    for match in PLACEHOLDER.finditer(text):
        if match.group() == "%%":
            continue
        number = match.group("number")
        substitution = match.group("substitution")
        kind = match.group("kind")
        if substitution:
            found.used.append(substitution)
            content = localization.substitutions.get(substitution)
            if content is None:
                found.problems.append(f"substitution {substitution} is not defined")
                continue
            number = number or content.get("argNum")
            kind = content.get("formatSpecifier", "")
            # Its texts can name further arguments. They count as used here.
            for leaf in localization.leaves:
                if leaf.substitution == substitution:
                    for inner in PLACEHOLDER.finditer(leaf.value):
                        if inner.group("number") and inner.group("kind"):
                            found.kinds.setdefault(
                                int(inner.group("number")), f"%{inner.group('kind')}"
                            )
        elif number:
            numbered = True
        else:
            plain = True
            plain_kinds.append(kind)
        if number:
            position = int(number)
        else:
            following += 1
            position = following
        kind = f"%{kind}"
        if found.kinds.setdefault(position, kind) != kind:
            found.problems.append(f"argument {position} is both {found.kinds[position]} and {kind}")
    if numbered and plain:
        found.problems.append("mixes placeholders with and without a number")
    found.ambiguous = next((f"%{kind}" for kind in plain_kinds if plain_kinds.count(kind) > 1), "")
    return found


def stands_for_one_number(language: str, form: str) -> bool:
    return form in ("zero", "two") or (form == "one" and language not in ONE_IS_SEVERAL_NUMBERS)


def counted_argument(expected: Dict[int, str]) -> Optional[int]:
    """The argument that plural forms without a substitution depend on."""
    numbers = [position for position, kind in sorted(expected.items()) if INTEGER.search(kind)]
    return numbers[0] if numbers else None


def placeholder_problems(
    language: str, source: str, leaf: Leaf, own: Localization, expected: Dict[int, str]
) -> List[str]:
    if leaf.substitution:
        if stands_for_one_number(language, leaf.plural) or ARGUMENT.search(leaf.value):
            return []
        return ["%arg is missing"]

    found = arguments(leaf.value, own)
    if found.problems:
        return found.problems
    problems = []
    for position in sorted(set(expected) | set(found.kinds)):
        wanted, given = expected.get(position), found.kinds.get(position)
        if wanted == given:
            continue
        if wanted is None:
            problems.append(f"argument {position} ({given}) is not in the English text")
        elif given is not None:
            problems.append(f"argument {position} is {given}, in English {wanted}")
        elif not (
            position == counted_argument(expected)
            and stands_for_one_number(language, leaf.plural)
        ):
            problems.append(f"argument {position} ({wanted}) is missing")
    # Without arguments the text is not a format, and a single percent sign is fine.
    if expected and not problems and "%" in PLACEHOLDER.sub("", leaf.value):
        problems.append("a single %, write %%")
    # Nobody can see here whether the order changed. With numbers it is right in any order.
    if language != source and found.ambiguous and not problems:
        problems.append(f"several {found.ambiguous}, number them: %1$… and %2$…")
    return problems


def counted_by(group: PluralGroup, owner: Localization, expected: Dict[int, str]) -> Optional[int]:
    if group.substitution:
        return owner.substitutions[group.substitution].get("argNum", 1)
    return counted_argument(expected)


def term_problems(key: str, english: str, translation: str) -> List[str]:
    problems = []
    for term in TERMS_THAT_STAY_ENGLISH:
        if isinstance(term, Label):
            if term.key == key:
                # A label is the whole text, the words in it need no second look.
                return [] if translation == english else [f'"{english}" stays as it is']
            continue
        if re.search(term.english, english) and not re.search(term.kept, translation):
            problems.append(f'"{term.name}" stays English')
    return problems


def term_hints(key: str, english: str, translation: str) -> List[str]:
    """Terms that are there, but less often than in English. One may have been translated."""
    if Label(key) in TERMS_THAT_STAY_ENGLISH:
        return []
    hints = []
    for term in TERMS_THAT_STAY_ENGLISH:
        if isinstance(term, Label) or term.name in NOT_COUNTED:
            continue
        wanted = len(re.findall(term.english, english))
        given = len(re.findall(term.kept, translation))
        if 0 < given < wanted:
            times = "1 time" if given == 1 else f"{given} times"
            hints.append(f'hint: has "{term.name}" {times}, in English {wanted} times')
    return hints


def without_placeholders(text: str, instead: str) -> str:
    # %arg first, or the other pattern takes "%a" and leaves "rg".
    return PLACEHOLDER.sub(instead, ARGUMENT.sub(instead, text))


def plain_text(text: str) -> str:
    """Letters and placeholders only. Quotes and full stops are what a translator changes first.

    A hyphen inside a word stays: "DNS-Name" is German, not the English "DNS name".
    """
    letter = r"[^\W\d_]"
    found = re.findall(rf"%|{letter}|(?<={letter})-(?={letter})", without_placeholders(text, "%"))
    return "".join(found).casefold()


def has_words_to_translate(text: str) -> bool:
    """Several words, and at least one of them is neither a term nor a name."""
    words = re.compile(r"[^\W\d_]{2,}")
    text = without_placeholders(text, " ")
    rest = TECHNICAL.sub(" ", text)
    # First, because "resource" alone would leave the "network" of a "network resource" behind.
    # Labels of one word stay out: "users" and "groups" are ordinary words in a text.
    for term in TERMS_THAT_STAY_ENGLISH:
        if isinstance(term, Label) and " " in term.key:
            rest = re.sub(rf"(?i)\b{re.escape(term.key.removesuffix('s'))}s?\b", " ", rest)
    for term in TERMS_THAT_STAY_ENGLISH:
        if isinstance(term, Word):
            # With the ending, or the "s" of "peers" would count as a word.
            rest = re.sub(rf"{term.english}\w*", " ", rest)
    return len(words.findall(text)) > 1 and bool(words.findall(rest))


def is_left_in_english(language: str, key: str, english: Localization, leaf: Leaf) -> bool:
    if (language, key) in MAY_BE_THE_SAME_AS_IN_ENGLISH or Label(key) in TERMS_THAT_STAY_ENGLISH:
        return False
    return has_words_to_translate(leaf.value) and plain_text(leaf.value) in {
        plain_text(own.value) for own in english.leaves
    }


def check_string(
    catalog: str, key: str, entry: dict, language: str, source: str
) -> List[Finding]:
    findings: List[Finding] = []

    def report(kind: str, detail: str, form: str = "") -> None:
        findings.append(Finding(language, catalog, key, kind, detail, form))

    localizations = entry.get("localizations", {})
    # Xcode leaves the English text out if it is the same as the key.
    key_only = {"stringUnit": {"state": "translated", "value": key}}
    english = Localization(localizations.get(source, key_only))
    if language == source:
        own = english
    elif language in localizations:
        own = Localization(localizations[language])
    else:
        report("missing", "missing")
        return findings
    if not own.leaves:
        report("empty", "has no text")
        return findings

    from_key = Localization(key_only)
    key_arguments = arguments(key, from_key).kinds

    def expected_for(leaf: Leaf) -> Dict[int, str]:
        # The key is what the code passes. Keys such as NSFaceIDUsageDescription show
        # no arguments, there the English text has to do.
        if key_arguments:
            return key_arguments
        reference = english.reference(leaf)
        return arguments(reference.value, english).kinds if reference else {}

    if not {"other", *own.devices} >= set(english.devices) and own.devices:
        missing = sorted(set(english.devices) - set(own.devices))
        report("device", f"device forms missing: {', '.join(missing)}")
    elif own.devices and "other" in english.devices and "other" not in own.devices:
        report("device", "device forms missing: other")

    needed = LANGUAGES[language]
    counted = set()
    for group in own.plurals:
        counted.add(counted_by(group, own, expected_for(Leaf("", "", group.device))))
        missing = [form for form in needed if form not in group.forms]
        if missing:
            place = Leaf("", "", group.device, "", group.substitution).form
            report("plural", f"plural forms missing: {', '.join(missing)}", place)
    if len(needed) > 1:
        wanted = {
            counted_by(group, english, expected_for(Leaf("", "", group.device)))
            for group in english.plurals
        }
        for position in sorted(wanted - counted, key=lambda number: number or 0):
            report(
                "plural",
                f"no plural forms for argument {position}, needs {', '.join(needed)}",
            )

    used = set()
    for leaf in own.leaves:
        # Xcode marks English texts as new that it took from the code by itself.
        if leaf.state != "translated" and not (language == source and leaf.state == "new"):
            report("state", f"is marked as {leaf.state or 'nothing'}, not as translated", leaf.form)
        if not leaf.value.strip():
            report("empty", "empty", leaf.form)
            continue
        if not leaf.substitution:
            used.update(arguments(leaf.value, own).used)
        problems = placeholder_problems(language, source, leaf, own, expected_for(leaf))
        if problems:
            report("placeholder", "; ".join(problems), leaf.form)
        if EM_DASH in leaf.value:
            report("em-dash", "has an em-dash", leaf.form)
        if language != source:
            reference = english_text_for(english, leaf)
            for problem in term_problems(key, reference, leaf.value):
                report("term", problem, leaf.form)
            for hint in term_hints(key, reference, leaf.value):
                report("hint", hint, leaf.form)
            if is_left_in_english(language, key, english, leaf):
                report("english", "is the same as in English", leaf.form)
    for unused in sorted(set(own.substitutions) - used):
        report("placeholder", f"substitution {unused} is not used")
    return findings


def english_text_for(english: Localization, leaf: Leaf) -> str:
    if leaf.substitution:
        for plural in (leaf.plural, "other"):
            for own in english.leaves:
                if own.substitution == leaf.substitution and own.plural == plural:
                    return own.value
        return ""
    reference = english.reference(leaf)
    return reference.value if reference else ""


def check_catalog(catalog: str, data: dict, languages: List[str]) -> List[Finding]:
    source = data.get("sourceLanguage", "en")
    strings = {
        key: entry
        for key, entry in data["strings"].items()
        if entry.get("shouldTranslate", True)
    }
    return [
        finding
        for language in languages
        for key, entry in strings.items()
        for finding in check_string(catalog, key, entry, language, source)
    ]


def fold_untouched(findings: List[Finding], catalog: str, total: int) -> List[Finding]:
    """One line instead of a thousand for a language that nobody has started."""
    missing = [finding for finding in findings if finding.kind == "missing"]
    if total < 2 or len(missing) < total:
        return findings
    detail = f"not started, all {total} strings are missing"
    return [Finding(missing[0].language, catalog, "", "missing", detail, count=total)]


def main(arguments_: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Checks the translations in string catalogs.")
    parser.add_argument("--language", choices=list(LANGUAGES), metavar="CODE")
    parser.add_argument("catalogs", nargs="*", type=Path, metavar="catalog")
    options = parser.parse_args(arguments_)

    catalogs = []
    for path in options.catalogs or CATALOGS:
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            total = sum(1 for entry in data["strings"].values() if entry.get("shouldTranslate", True))
        except (OSError, ValueError, KeyError, TypeError) as error:
            print(f"{path}: cannot be read: {error}", file=sys.stderr)
            return 2
        catalogs.append((path.name, data, total))

    counts, hints = {}, {}
    for language in [options.language] if options.language else LANGUAGES:
        findings = []
        for catalog, data, total in catalogs:
            found = check_catalog(catalog, data, [language])
            findings += fold_untouched(found, catalog, total)
        for finding in findings:
            print(finding.line())
        hints[language] = sum(1 for finding in findings if finding.kind == "hint")
        counts[language] = sum(finding.count for finding in findings) - hints[language]
    for language, count in counts.items():
        print(f"{language} {count}" + (f", hints: {hints[language]}" if hints[language] else ""))
    return 1 if any(counts.values()) else 0


if __name__ == "__main__":
    sys.exit(main())
