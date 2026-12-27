# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Mutate a copy of Session's tokens, never the checkout or user data."""

from pathlib import Path
import tempfile
import unittest

from check_learning import (BUILDERS, CONTEXTS, HEADER, SOURCE, request_violations,
                            retry_violations, tokens, violations)


class LearningTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.stream = list(tokens(Path(__file__).resolve().parents[1] / SOURCE))

    def test_product(self):
        self.assertEqual(list(violations(self.stream)), [])

    def test_mutations(self):
        # Simulate edits to the parsed source without running Clang per case.
        words = [word for word, _ in self.stream]

        def replace(pattern, new, reason):
            old = pattern.split()
            matches = [i for i, word in enumerate(words)
                       if word == old[0] and words[i:i+len(old)] == old]
            self.assertTrue(matches, pattern)
            for i in matches:
                stream = self.stream.copy()
                stream[i:i+len(old)] = [(token, 1) for token in new.split()]
                self.assertIn(reason, str(list(violations(stream))), pattern)

        replace("learning_outside_undo_ = learning_id ;",
                "learning_outside_undo_ = learning_id ; learning_outside_undo_ = other ;",
                "finish previous learning")
        replace("ResolveLearning ( undo_contexts_ . front ( ) . learning_id , LearningDisposition :: kKeep ) ;",
                "", "before pop_front")
        replace("undo_contexts_ . clear ( ) ;", "undo_contexts_ . erase ( first , last ) ;",
                "unexpected change")
        replace("undo_contexts_ . clear ( ) ;", "skip ( ) ; undo_contexts_ . clear ( ) ;",
                "before clearing Undo")
        replace("undo_contexts_ . pop_back ( ) ;", "undo_contexts_ . pop_back ( ) ; return ;",
                "moved out by PopUndoContext")
        replace("learning_outside_undo_ = learning_id ;", "learning_outside_undo_ += learning_id ;",
                "access learning only")

        replace("std :: exchange ( learning_outside_undo_ , 0 )", "0",
                "expected one learning boundary: punctuation")
        for assignment in ("back ( ) . learning_id = 0", "front ( ) = UndoEntry { }"):
            replace("undo_contexts_ . clear ( ) ;",
                    f"undo_contexts_ . clear ( ) ; undo_contexts_ . {assignment} ;",
                    "do not overwrite")

        replace("ClearUndoContext ( ) ; } client_revision_ =", "} client_revision_ =",
                "expire Undo on a client revision")
        replace("DiscardRetry ( ) ; if ( delegated", "if ( delegated",
                "expire Undo on a client revision")
        replace("delegated != input . context ( ) . revision ( )", "false",
                "expire Undo on a client revision")
        replace("!= commands :: SessionCommand :: GET_STATUS ) { FollowClientRevision",
                "== commands :: SessionCommand :: GET_STATUS ) { FollowClientRevision",
                "GET_STATUS must leave Undo intact")
        replace("FollowClientRevision ( * command ) ;", "", "follow revision in")
        replace("std :: exchange ( LastCommitLearning ( ) , 0 )", "LastCommitLearning ( )",
                "move the last learning ID")
        replace("|| context_ -> client_context ( ) . is_private_input ( )", "|| false",
                "release learning under private input")

        renew = "revision ( ) ) { context_ -> mutable_converter ( ) -> RenewLearningContext ("
        replace(f"{renew} FieldLearningEnd ( ) )", f"{renew} LearningEnd :: kNow )",
                "expire Undo on a client revision")

    def test_requests(self):
        def reasons(path, code):
            return [reason for _, reason in
                    request_violations(path, [(word, 1) for word in code.split()])]

        other = "src/prediction/predictor.cc"
        for code in ("auto r = ConversionRequestBuilder :: From ( request ) . Build ( ) ;",
                     "bool Predict ( const ConversionRequest & request ) ;",
                     "ConversionRequest request = builder . Build ( ) ;",
                     "void SetContext ( int context ) ;"):
            self.assertEqual(reasons(other, code), [], code)
        for code, reason in (
                ("auto r = ConversionRequestBuilder ( ) . Build ( ) ;", "start a request"),
                ("ConversionRequestBuilder builder ;", "start a request"),
                ("ConversionRequestBuilder ( id , empty ) ;", "start a request"),
                ("builder . SetContextView ( empty ) ;", "give the context"),
                ("builder . SetConversionRequest ( base ) ;", "give the context"),
                ("Finish ( ConversionRequest ( ) ) ;", "without a builder"),
                ("ConversionRequest request ;", "without a builder"),
                ("const ConversionRequest request { } ;", "without a builder"),
                ("std :: make_unique < ConversionRequest > ( ) ;", "without a builder")):
            self.assertIn(reason, str(reasons(other, code)), code)
        empty = "Convert ( composer , commands :: Context :: default_instance ( ) ) ;"
        self.assertIn("empty context", str(reasons("src/session/session.cc", empty)))
        self.assertEqual(reasons("src/client/client.cc", empty), [])
        for code in ("Convert ( composer , commands :: Context ( ) ) ;",
                     "Convert ( composer , commands :: Context { } ) ;",
                     "commands :: Context empty ;",
                     "const commands :: Context empty { } ;",
                     "commands :: Context empty = { } ;",
                     "std :: make_unique < commands :: Context > ( ) ;"):
            for path in ("src/session/session.cc", "src/engine/engine_converter.cc"):
                self.assertIn("empty context", str(reasons(path, code)), code)
            self.assertEqual(reasons("src/client/client.cc", code), [], code)
        for code in ("bool Convert ( const commands :: Context & context ) ;",
                     "commands :: Context context = input . context ( ) ;",
                     "std :: optional < commands :: Context > context_ ;"):
            self.assertEqual(reasons("src/session/session.cc", code), [], code)
        for path, uses in CONTEXTS.items():
            code = " ".join(uses)
            self.assertEqual(reasons(path, code), [], path)
            self.assertIn("empty context", str(reasons(path, f"{code} {uses[0]}")), path)
            self.assertIn("expected 1 more", str(reasons(path, "")), path)
        for path, uses in BUILDERS.items():
            code = " ".join(uses)
            self.assertEqual(reasons(path, code), [], path)
            # Neither one more nor one that is no longer there.
            self.assertIn("start a request", str(reasons(path, f"{code} {uses[0]}")), path)
            self.assertIn("expected 1 more", str(reasons(path, "")), path)

    def test_retry_lists(self):
        stream = list(tokens(Path(__file__).resolve().parents[1] / HEADER))
        self.assertEqual(list(retry_violations(stream)), [])
        words = [word for word, _ in stream]
        at = words.index("live_conversion_active_")
        for added in ("bool added_ = false ;", "std :: string added_ ;", "int added_ { } ;",
                      "int added_ [ 2 ] ;", "int added_ ABSL_GUARDED_BY ( mutex ) ;",
                      "int live_conversion_active_ , added_ ;", "int added_ : 1 ;",
                      "int live_conversion_active_ = 1 , added_ = 2 ;",
                      "[ [ maybe_unused ] ] int added_ ;"):
            changed = stream[:at-1] + [(word, 1) for word in added.split()] + stream[at-1:]
            self.assertIn("added_", str(list(retry_violations(changed))), added)
        for name in ("zenz_rejection_withheld_", "zenz_live_", "undo_contexts_"):
            entry = ["&", "Session", "::", name, ","]
            i = next(i for i in range(len(words)) if words[i:i+5] == entry)
            self.assertIn(name, str(list(retry_violations(stream[:i] + stream[i+5:]))))
            self.assertIn(name, str(list(retry_violations(stream[:i] + stream[i:i+5] + stream[i:]))))

    def test_lexer(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "case.cc"
            path.write_text('/* a\nlearning_outside_undo_ = id; */\n"undo_contexts_.clear()";\n'
                            '#if 0\nlearning_outside_undo_ = wrong;\n#endif\n')
            errors = list(violations(list(tokens(path))))
            self.assertEqual([line for line, reason in errors if "finish previous" in reason], [5])
            self.assertTrue(any("expected one learning boundary" in reason for _, reason in errors))


if __name__ == "__main__":
    unittest.main()
