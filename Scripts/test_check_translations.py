"""Tests for check-translations.py. Run: python3 -m unittest test_check_translations"""

import contextlib
import importlib.util
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

# The dash in the file name keeps a normal import from working.
_path = Path(__file__).resolve().parent / "check-translations.py"
_spec = importlib.util.spec_from_file_location("check_translations", _path)
check = importlib.util.module_from_spec(_spec)
sys.modules["check_translations"] = check
_spec.loader.exec_module(check)


def unit(value, state="translated"):
    return {"stringUnit": {"state": state, "value": value}}


def plural(**forms):
    return {"variations": {"plural": {form: unit(value) for form, value in forms.items()}}}


def device(**forms):
    return {
        "variations": {
            "device": {
                name: unit(value) if isinstance(value, str) else value
                for name, value in forms.items()
            }
        }
    }


def substitution(number, forms, kind="lld"):
    return {"argNum": number, "formatSpecifier": kind, **plural(**forms)}


def catalog(key, localizations, **extra):
    return {
        "sourceLanguage": "en",
        "strings": {key: {"localizations": localizations, **extra}},
        "version": "1.0",
    }


PEERS_EN = plural(one="%lld peer", other="%lld peers")


class CheckCase(unittest.TestCase):
    def findings(self, language, key, localizations, **extra):
        return check.check_catalog("Test", catalog(key, localizations, **extra), [language])

    def assertClean(self, language, key, localizations, **extra):
        found = self.findings(language, key, localizations, **extra)
        self.assertEqual([f.line() for f in found], [])

    def assertOne(self, kind, language, key, localizations, text="", **extra):
        found = self.findings(language, key, localizations, **extra)
        self.assertEqual([f.kind for f in found], [kind], [f.line() for f in found])
        self.assertEqual(found[0].language, language)
        self.assertIn(text, found[0].line())


class MissingAndEmpty(CheckCase):
    def test_missing_language(self):
        self.assertOne("missing", "de", "Save", {"fr": unit("Enregistrer")})

    def test_missing_without_any_localization(self):
        data = {"sourceLanguage": "en", "strings": {"Save": {}}}
        self.assertEqual([f.kind for f in check.check_catalog("Test", data, ["de"])], ["missing"])

    def test_english_may_live_in_the_key_alone(self):
        data = {"sourceLanguage": "en", "strings": {"Save": {}}}
        self.assertEqual(check.check_catalog("Test", data, ["en"]), [])

    def test_empty(self):
        self.assertOne("empty", "de", "Save", {"de": unit("")})

    def test_only_spaces(self):
        self.assertOne("empty", "de", "Save", {"de": unit(" \u00a0")})

    def test_localization_without_any_text(self):
        self.assertOne("empty", "de", "Save", {"de": {}})

    def test_empty_plural_form(self):
        self.assertOne(
            "empty", "de", "%lld days", {"de": plural(one="%lld Tag", other="")}, "other"
        )


class State(CheckCase):
    def test_needs_review(self):
        self.assertOne("state", "de", "Save", {"de": unit("Sichern", "needs_review")})

    def test_new(self):
        self.assertOne("state", "de", "Save", {"de": unit("Sichern", "new")})

    def test_new_is_normal_for_english(self):
        self.assertClean("en", "%@ and %@", {"en": unit("%1$@ and %2$@", "new")})

    def test_english_that_needs_review(self):
        self.assertOne("state", "en", "Save", {"en": unit("Save", "needs_review")})


class Placeholders(CheckCase):
    def test_kind(self):
        self.assertOne("placeholder", "de", "Port %lld", {"de": unit("Port %@")}, "%lld")

    def test_length_belongs_to_the_kind(self):
        self.assertOne("placeholder", "de", "Port %lld", {"de": unit("Port %d")})

    def test_missing(self):
        self.assertOne("placeholder", "de", "Delete %@?", {"de": unit("Wirklich löschen?")})

    def test_extra(self):
        self.assertOne("placeholder", "de", "Delete %@?", {"de": unit("%@ von %@ löschen?")})

    def test_position_swapped_without_numbers(self):
        self.assertOne("placeholder", "de", "%lld for %@", {"de": unit("Für %@ %lld")})

    def test_wrong_number(self):
        self.assertOne("placeholder", "de", "Delete %@?", {"de": unit("%2$@ löschen?")})

    def test_dollar_forgotten(self):
        self.assertOne("placeholder", "de", "%@ to %@", {"de": unit("%1@ bis %2@")})

    def test_numbered_and_plain_mixed(self):
        self.assertOne("placeholder", "de", "%@ to %@", {"de": unit("%1$@ bis %@")})

    def test_single_percent_sign(self):
        self.assertOne("placeholder", "de", "%lld%% used", {"de": unit("%lld % belegt")})

    def test_reordered_with_numbers(self):
        self.assertClean(
            "ja", "%@ to %@", {"en": unit("%1$@ to %2$@", "new"), "ja": unit("%2$@ へ、%1$@ から")}
        )

    def test_reordered_kinds_with_numbers(self):
        self.assertClean("de", "%lld for %@", {"de": unit("Für %2$@: %1$lld")})

    def test_one_argument_used_twice(self):
        self.assertClean("de", "Delete %@?", {"de": unit("%1$@ löschen? %1$@ ist dann weg.")})

    def test_percent_sign(self):
        self.assertClean("de", "%lld%% used", {"de": unit("%lld %% belegt")})

    def test_percent_sign_in_a_text_without_arguments(self):
        self.assertClean("de", "All of it, 100%", {"de": unit("Alles, 100 %")})

    def test_english_value_against_its_key(self):
        self.assertOne("placeholder", "en", "%@ of %lld", {"en": unit("%1$@ of %2$@", "new")})


class Plurals(CheckCase):
    def test_missing_form(self):
        self.assertOne(
            "plural",
            "pl",
            "%lld days",
            {"pl": plural(one="%lld dzień", few="%lld dni", other="%lld dnia")},
            "many",
        )

    def test_missing_other(self):
        self.assertOne("plural", "ja", "%lld days", {"ja": plural(one="%lld日")}, "other")

    def test_no_forms_where_english_has_them(self):
        self.assertOne("plural", "de", "%lld peers", {"en": PEERS_EN, "de": unit("%lld Peers")})

    def test_forms_only_in_the_translation(self):
        self.assertClean("de", "%lld more", {"de": plural(one="noch %lld", other="noch %lld")})

    def test_english_form_missing(self):
        self.assertOne("plural", "en", "%lld peers", {"en": plural(other="%lld peers")}, "one")

    def test_polish(self):
        self.assertClean(
            "pl",
            "%lld days",
            {"pl": plural(one="%lld dzień", few="%lld dni", many="%lld dni", other="%lld dnia")},
        )

    def test_japanese_with_only_other(self):
        self.assertClean("ja", "%lld peers", {"en": PEERS_EN, "ja": plural(other="%lld Peer")})

    def test_japanese_without_forms(self):
        self.assertClean("ja", "%lld peers", {"en": PEERS_EN, "ja": unit("%lld Peer")})

    def test_czech_many_is_for_fractions_only(self):
        self.assertClean(
            "cs", "%lld days", {"cs": plural(one="%lld den", few="%lld dny", other="%lld dní")}
        )

    def test_french_needs_many_for_a_million(self):
        self.assertOne(
            "plural", "fr", "%lld days", {"fr": plural(one="%lld jour", other="%lld jours")}, "many"
        )

    def test_number_may_be_written_out_if_the_form_is_for_one_number(self):
        self.assertClean("de", "%lld days", {"de": plural(one="Ein Tag", other="%lld Tage")})

    def test_number_must_stay_if_the_form_is_for_several(self):
        self.assertOne(
            "placeholder",
            "ru",
            "%lld days",
            {"ru": plural(one="Один день", few="%lld дня", many="%lld дней", other="%lld дня")},
            "one",
        )

    def test_the_other_argument_must_stay_in_every_form(self):
        self.assertOne(
            "placeholder",
            "de",
            "%lld days for %@",
            {"de": plural(one="Ein Tag", other="%1$lld Tage für %2$@")},
        )

    def test_placeholder_wrong_in_one_form(self):
        self.assertOne(
            "placeholder",
            "de",
            "%lld days",
            {"de": plural(one="%lld Tag", other="%@ Tage")},
            "other",
        )


class Substitutions(CheckCase):
    KEY = "%lld files in %lld folders"
    EN = {
        **unit("%#@files@ in %#@folders@"),
        "substitutions": {
            "files": substitution(1, {"one": "%arg file", "other": "%arg files"}),
            "folders": substitution(2, {"one": "%arg folder", "other": "%arg folders"}),
        },
    }

    def german(self, value="%#@files@ in %#@folders@", files=None, folders=None):
        return {
            **unit(value),
            "substitutions": {
                "files": files or substitution(1, {"one": "%arg Datei", "other": "%arg Dateien"}),
                "folders": folders
                or substitution(2, {"one": "%arg Ordner", "other": "%arg Ordnern"}),
            },
        }

    def test_clean(self):
        self.assertClean("en", self.KEY, {"en": self.EN})
        self.assertClean("de", self.KEY, {"en": self.EN, "de": self.german()})

    def test_reordered(self):
        self.assertClean(
            "de", self.KEY, {"en": self.EN, "de": self.german("In %#@folders@: %#@files@")}
        )

    def test_japanese_without_substitutions(self):
        self.assertClean(
            "ja", self.KEY, {"en": self.EN, "ja": unit("%2$lldフォルダに%1$lldファイル")}
        )

    def test_german_without_substitutions(self):
        found = self.findings(
            "de", self.KEY, {"en": self.EN, "de": unit("%1$lld Dateien in %2$lld Ordnern")}
        )
        self.assertEqual([f.kind for f in found], ["plural", "plural"])

    def test_missing_form(self):
        self.assertOne(
            "plural",
            "de",
            self.KEY,
            {"en": self.EN, "de": self.german(files=substitution(1, {"other": "%arg Dateien"}))},
            "files",
        )

    def test_not_used(self):
        self.assertOne(
            "placeholder",
            "de",
            self.KEY,
            {"en": self.EN, "de": self.german("%1$lld Dateien in %#@folders@")},
            "files",
        )

    def test_not_defined(self):
        german = self.german()
        del german["substitutions"]["files"]
        # Its plural forms are gone with it, so this one fault has two findings.
        found = self.findings("de", self.KEY, {"en": self.EN, "de": german})
        self.assertEqual([f.kind for f in found], ["plural", "placeholder"])
        self.assertIn("files is not defined", found[1].line())

    def test_argument_inside_a_substitution(self):
        forms = {"one": "%arg Datei von %2$@", "other": "%arg Dateien von %2$@"}
        german = {**unit("%#@files@"), "substitutions": {"files": substitution(1, forms)}}
        english = {
            **unit("%#@files@ of %2$@"),
            "substitutions": {
                "files": substitution(1, {"one": "%arg file", "other": "%arg files"})
            },
        }
        self.assertClean("de", "%lld files of %@", {"en": english, "de": german})

    def test_wrong_kind(self):
        self.assertOne(
            "placeholder",
            "de",
            self.KEY,
            {
                "en": self.EN,
                "de": self.german(
                    files=substitution(1, {"one": "%arg Datei", "other": "%arg Dateien"}, "@")
                ),
            },
        )

    def test_number_left_out(self):
        self.assertOne(
            "placeholder",
            "de",
            self.KEY,
            {
                "en": self.EN,
                "de": self.german(
                    files=substitution(1, {"one": "%arg Datei", "other": "Dateien"})
                ),
            },
            "files",
        )


class Devices(CheckCase):
    EN = device(iphone="Tap %@", other="Click %@")

    def test_clean(self):
        self.assertClean(
            "de", "Tap %@", {"en": self.EN, "de": device(iphone="%@ antippen", other="%@ klicken")}
        )

    def test_one_text_for_all_devices(self):
        self.assertClean("de", "Tap %@", {"en": self.EN, "de": unit("%@ wählen")})

    def test_placeholder_wrong_on_one_device(self):
        self.assertOne(
            "placeholder",
            "de",
            "Tap %@",
            {"en": self.EN, "de": device(iphone="Antippen", other="%@ klicken")},
            "iphone",
        )

    def test_form_missing(self):
        self.assertOne(
            "device", "de", "Tap %@", {"en": self.EN, "de": device(iphone="%@ antippen")}, "other"
        )

    def test_plural_inside_a_device(self):
        english = device(iphone=PEERS_EN, other=PEERS_EN)
        good = plural(one="%lld Peer", other="%lld Peers")
        self.assertClean(
            "de", "%lld peers", {"en": english, "de": device(iphone=good, other=good)}
        )
        self.assertOne(
            "plural",
            "de",
            "%lld peers",
            {"en": english, "de": device(iphone=plural(other="%lld Peers"), other=good)},
            "iphone",
        )


class Dashes(CheckCase):
    def test_translation(self):
        self.assertOne("em-dash", "ru", "This is a name", {"ru": unit("Это \u2014 имя")})

    def test_english_key(self):
        self.assertOne("em-dash", "en", "Gone \u2014 try again", {})

    def test_shorter_dash_and_hyphen(self):
        self.assertClean("de", "Ports 1-5", {"de": unit("Ports 1\u20135, E-Mail")})


class Terms(CheckCase):
    def test_translated_term(self):
        for language, english, translation in [
            ("de", "Delete peer", "Gerät löschen"),
            ("fr", "Delete policy", "Supprimer la politique"),
            ("es", "Revoke setup key", "Revocar la clave de configuración"),
            ("fr", "1 resource", "1 ressource"),
            ("de", "All of these posture checks", "Alle diese Zustandsprüfungen"),
            ("it", "New service user", "Nuovo utente di servizio"),
            ("ru", "Use the NetBird dashboard", "Откройте панель НетБёрд"),
            ("de", "Every one is in the group All.", "Alle sind in der Gruppe Alle."),
            ("de", "Open Users in the menu", "Öffne Benutzer im Menü"),
            ("de", "Under Access Tokens, create one.", "Erstelle unter Zugriffstoken eins."),
        ]:
            with self.subTest(english=english, language=language):
                self.assertOne("term", language, english, {language: unit(translation)})

    def test_label_must_be_the_same_word(self):
        self.assertOne("term", "de", "Users", {"de": unit("Benutzer")})
        self.assertOne("term", "de", "Setup Keys", {"de": unit("Setup Keys-Liste")})

    def test_role_user_by_its_key(self):
        self.assertOne(
            "term", "de", "Role User", {"en": unit("User"), "de": unit("Benutzer")}, "User"
        )
        self.assertClean("de", "User", {"de": unit("Benutzer")})

    def test_inflected_and_compounded(self):
        for language, english, translation in [
            ("de", "Delete setup key", "Setup-Key löschen"),
            ("hu", "No peer selected", "Nincs kiválasztott peer"),
            ("pl", "The peers are gone", "Nie ma już peerów"),
            ("fi", "Policies not loaded", "Policyjen lataus epäonnistui"),
            ("sv", "No policy selected", "Ingen policy vald"),
            ("ja", "No setup key selected", "Setup Keyが選択されていません"),
            ("tr", "Every one is in the group All.", "Herkes All'da."),
            ("ja", "Every one is in the group All.", "全員がグループAllに属します。"),
            ("fr", "No posture checks", "Aucun Posture\u00a0Check"),
        ]:
            with self.subTest(english=english, language=language):
                self.assertClean(language, english, {language: unit(translation)})

    def test_words_that_only_look_like_terms(self):
        self.assertClean("de", "All ports", {"de": unit("Alle Ports")})
        self.assertClean("de", "It is off. All is well.", {"de": unit("Aus. Alles ist gut.")})
        self.assertClean("de", "Delete user", {"de": unit("Benutzer löschen")})
        self.assertClean("de", "Access tokens", {"de": unit("Zugriffstoken")})

    def test_term_in_one_plural_form(self):
        self.assertOne(
            "term",
            "de",
            "%lld peers",
            {"en": PEERS_EN, "de": plural(one="%lld Peer", other="%lld Geräte")},
            "other",
        )


class TermsNamedMoreThanOnce(CheckCase):
    ENGLISH = "Peers use a policy. Other peers do not."

    def test_one_of_them_translated(self):
        self.assertOne(
            "hint",
            "de",
            self.ENGLISH,
            {"de": unit("Ger\u00e4te nutzen eine Policy. Andere Peers nicht.")},
            '"Peer" 1 time, in English 2 times',
        )

    def test_none_of_them_is_more_than_a_hint(self):
        self.assertOne(
            "term", "de", self.ENGLISH, {"de": unit("Ger\u00e4te nutzen eine Policy. Andere nicht.")}
        )

    def test_names_are_not_counted(self):
        self.assertClean(
            "pl",
            "Carnelian could not find out. If you save again, Carnelian asks NetBird.",
            {"pl": unit("Carnelian nie m\u00f3g\u0142 tego ustali\u0107. Zapisz ponownie, a zapyta NetBird.")},
        )
        self.assertOne("term", "pl", "Carnelian is locked", {"pl": unit("Aplikacja zablokowana")})

    def test_all_of_them_there(self):
        self.assertClean(
            "de", self.ENGLISH, {"de": unit("Peers nutzen eine Policy. Andere Peers nicht.")}
        )

    def test_more_often_than_in_english(self):
        self.assertClean(
            "de", "A peer uses it. Others do not.", {"de": unit("Ein Peer nutzt es. Andere Peers nicht.")}
        )


class LeftInEnglish(CheckCase):
    def test_sentence(self):
        self.assertOne("english", "de", "Try again later.", {"de": unit("Try again later.")})

    def test_two_words(self):
        self.assertOne("english", "de", "Save changes", {"de": unit("Save changes")})

    def test_one_word_next_to_a_term(self):
        self.assertOne("english", "de", "Delete peer", {"de": unit("Delete peer")})

    def test_only_terms_and_a_number(self):
        resources = plural(one="%lld network resource", other="%lld network resources")
        for language in ("de", "nl"):
            with self.subTest(language=language):
                self.assertClean(
                    language, "%lld network resources", {"en": resources, language: resources}
                )
        self.assertClean("de", "%lld Exit Nodes, %lld peers", {
            "en": unit("%1$lld Exit Nodes, %2$lld peers"), "de": unit("%1$lld Exit Nodes, %2$lld peers"),
        })

    def test_ordinary_word_next_to_a_term_of_two_words(self):
        for text in ("Delete network resource", "%lld network resources left"):
            with self.subTest(text=text):
                self.assertOne("english", "de", text, {"de": unit(text)})

    def test_label_of_one_word_is_an_ordinary_word_in_a_text(self):
        # "Users" and "Groups" are labels, but "user" and "group" get translated in a text.
        for text in ("%lld users, %@ groups", "%lld service users, %@ groups"):
            with self.subTest(text=text):
                self.assertOne("english", "de", text, {"de": unit(text)})

    def test_other_case_spaces_and_numbers(self):
        self.assertOne(
            "english", "de", "Peer %@ of %@", {"de": unit("peer %1$@\u00a0 of %2$@")}
        )

    def test_other_punctuation(self):
        for language, english, translation in [
            ("fr", "Delete the group \u201c%@\u201d?", "Delete the group \u00ab\u00a0%@\u00a0\u00bb\u00a0?"),
            ("pl", "Delete the group \u201c%@\u201d?", "Delete the group \u201e%@\u201d?"),
            ("ja", "This cannot be undone.", "This cannot be undone\u3002"),
            ("fr", "Try again", "Try again."),
        ]:
            with self.subTest(language=language, english=english):
                self.assertOne("english", language, english, {language: unit(translation)})

    def test_hyphen_makes_it_a_word_of_another_language(self):
        self.assertClean("de", "DNS name", {"de": unit("DNS-Name")})
        self.assertOne("english", "de", "Auto-assigned groups", {"de": unit("Auto-assigned groups")})

    def test_argument_of_a_substitution_is_no_word(self):
        english = {
            **unit("%#@minutes@"),
            "substitutions": {"minutes": substitution(1, {"one": "%arg minute", "other": "%arg minutes"})},
        }
        french = {
            **unit("%#@minutes@"),
            "substitutions": {
                "minutes": substitution(
                    1, {"one": "%arg minute", "many": "%arg minutes", "other": "%arg minutes"}
                )
            },
        }
        self.assertClean("fr", "%lld minutes", {"en": english, "fr": french})

    def test_english_value_of_a_key(self):
        self.assertOne(
            "english", "de", "NSUsage", {"en": unit("Unlock the app"), "de": unit("Unlock the app")}
        )

    def test_form_that_only_the_translation_has(self):
        self.assertOne(
            "english",
            "pl",
            "%lld days left",
            {
                "en": plural(one="%lld day left", other="%lld days left"),
                "pl": plural(
                    one="%lld dzie\u0144", few="%lld days left", many="%lld dni", other="%lld dnia"
                ),
            },
            "few",
        )

    def test_single_words_are_often_the_same(self):
        for text in ["Name", "System", "Port %lld", "%lld peers", "NetBird SSH"]:
            with self.subTest(text=text):
                self.assertClean("sv", text, {"en": unit(text), "sv": unit(text)})

    def test_texts_without_words(self):
        for text in ["%@ (%@)", "%@: %@"]:
            with self.subTest(text=text):
                value = text.replace("%@", "%1$@", 1).replace("%@", "%2$@", 1)
                self.assertClean("de", text, {"de": unit(value)})

    def test_labels(self):
        for text in ["Network Admin", "Exit node", "Posture checks"]:
            with self.subTest(text=text):
                self.assertClean("de", text, {"de": unit(text)})

    def test_exceptions(self):
        self.assertClean(
            "fr",
            "Sources: %@. Destinations: %@.",
            {"fr": unit("Sources: %1$@. Destinations: %2$@.")},
        )

    def test_exceptions_are_for_one_language(self):
        self.assertOne(
            "english",
            "pl",
            "Sources: %@. Destinations: %@.",
            {"pl": unit("Sources: %1$@. Destinations: %2$@.")},
        )


class Numbers(CheckCase):
    def test_two_of_a_kind_need_numbers(self):
        self.assertOne(
            "placeholder", "de", "From %@ to %@", {"de": unit("Nach %@ von %@")}, "number"
        )
        self.assertClean("de", "From %@ to %@", {"de": unit("Nach %2$@ von %1$@")})

    def test_different_kinds_do_not(self):
        self.assertClean("de", "%lld for %@", {"de": unit("%lld f\u00fcr %@")})

    def test_plural_forms(self):
        self.assertOne(
            "placeholder",
            "de",
            "%lld of %lld",
            {"de": plural(one="%1$lld von %2$lld", other="%lld von %lld")},
            "other",
        )

    def test_english_follows_the_code(self):
        self.assertClean("en", "From %@ to %@", {"en": unit("From %@ to %@")})


class NotToTranslate(CheckCase):
    def test_left_alone(self):
        self.assertClean("de", "%@", {}, shouldTranslate=False)
        self.assertClean("de", "%@ \u2014", {"de": unit("", "new")}, shouldTranslate=False)


class CommandLine(unittest.TestCase):
    def run_script(self, data, *arguments):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "Made Up.xcstrings"
            path.write_text(data if isinstance(data, str) else json.dumps(data), encoding="utf-8")
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = check.main([*arguments, str(path)])
            return code, out.getvalue().splitlines(), err.getvalue()

    def test_clean(self):
        data = catalog("Save", {"de": unit("Sichern")})
        self.assertEqual(self.run_script(data, "--language", "de")[:2], (0, ["de 0"]))

    def test_finding(self):
        data = catalog("Save", {"de": unit("")})
        code, lines, _ = self.run_script(data, "--language", "de")
        self.assertEqual(code, 1)
        self.assertEqual(len(lines), 2)
        self.assertIn("Save", lines[0])
        self.assertEqual(lines[1], "de 1")

    def test_hint_keeps_the_exit_code(self):
        data = catalog(
            "Peers use it. Other peers do not.",
            {"de": unit("Peers nutzen es. Andere nicht.")},
        )
        code, lines, _ = self.run_script(data, "--language", "de")
        self.assertEqual((code, len(lines), lines[-1]), (0, 2, "de 0, hints: 1"))
        self.assertIn("hint: ", lines[0])

    def test_all_languages(self):
        code, lines, _ = self.run_script(catalog("Save", {"de": unit("Sichern")}))
        self.assertEqual(code, 1)
        self.assertEqual(len(check.LANGUAGES), 26)
        self.assertEqual(lines[-26:-23], ["en 0", "cs 1", "da 1"])
        self.assertIn("de 0", lines)

    def test_untouched_language_is_one_line_with_the_full_count(self):
        data = catalog("Save", {})
        data["strings"]["Back"] = {}
        data["strings"]["%@"] = {"shouldTranslate": False}
        code, lines, _ = self.run_script(data, "--language", "de")
        self.assertEqual((code, len(lines), lines[1]), (1, 2, "de 2"))
        self.assertIn("2 strings", lines[0])

    def test_line_break_in_a_key_stays_on_one_line(self):
        data = catalog("One\nTwo", {"de": unit("")})
        self.assertEqual(len(self.run_script(data, "--language", "de")[1]), 2)

    def test_not_a_catalog(self):
        code, lines, error = self.run_script("{")
        self.assertEqual((code, lines), (2, []))
        self.assertIn("Made Up.xcstrings", error)


if __name__ == "__main__":
    unittest.main()
