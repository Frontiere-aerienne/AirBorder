# PROCEDURAL: Exercise editorial patch boundaries without a model, credentials or network.
import importlib.util
from pathlib import Path
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / 'reporting/semantic_polish.py'
SPEC = importlib.util.spec_from_file_location('semantic_polish', SCRIPT)
POLISH = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(POLISH)
HEAD = 'a' * 40
TEXT = 'The gate is 108A and the arrival target is 17:05 in this controlled case.'
REVISED = 'The arrival target is 17:05 and the gate is 108A in this controlled case.'
# Protected values retain their order, so this rewrite is separately tested as invalid.
VALID = 'The gate is 108A and the target arrival is 17:05 in this controlled case.'


def report(paragraph):
    return '\\author{Original author}\n\n\\section{Introduction}\n\n' + paragraph + '\n\n\\appendix\n\nAppendix original remains intact in all editorial proposals.\n\n'


def proposal(original=TEXT, revised=VALID, approved=True):
    return {'head': HEAD, 'paragraphs': [{'original': original, 'proposed': revised}],
            'review': {'approved': approved, 'suggestions': ['Check the wording of the next action.']}}


class SemanticPolishTests(unittest.TestCase):
    def setUp(self):
        self.before = report('The previous wording describes another gate in a different controlled itinerary.')
        self.after = report(TEXT)

    def test_patch_preserves_source_and_separates_substantive_suggestions(self):
        patch, review = POLISH.prepare_patch(self.before, self.after, HEAD, proposal())
        self.assertIn('+' + VALID, patch)
        self.assertNotIn('Check the wording', patch)
        self.assertNotIn('author{', patch)
        self.assertTrue(review['approved'])
        self.assertIn(TEXT, self.after)

    def test_rejected_semantics_withholds_patch(self):
        patch, review = POLISH.prepare_patch(self.before, self.after, HEAD, proposal(approved=False))
        self.assertEqual(patch, '')
        self.assertFalse(review['approved'])

    def test_protected_gate_time_and_latex_are_rejected(self):
        for text in (VALID.replace('108A', '105'), VALID.replace('17:05', '17:15'),
                     VALID + '\\newcommand{bad}{x}', REVISED):
            with self.subTest(text=text), self.assertRaises(ValueError):
                POLISH.prepare_patch(self.before, self.after, HEAD, proposal(revised=text))

    def test_stale_or_mismatched_proposal_is_rejected(self):
        for change in ({'head': 'b' * 40}, {'paragraphs': []},
                       {'paragraphs': [{'original': VALID, 'proposed': TEXT}]},
                       {'review': {'approved': 'true', 'suggestions': []}}):
            candidate = proposal()
            candidate.update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                POLISH.prepare_patch(self.before, self.after, HEAD, candidate)

    def test_unchanged_nested_math_and_appendix_are_excluded(self):
        nested = '\\begin{verbatim}\n\n' + TEXT + '\n\n\\end{verbatim}\n\n'
        content = '\\section{Introduction}\n\n' + nested + 'The value is $x$ and must stay unchanged here.\n\n\\appendix\n\n' + TEXT + '\n\n'
        self.assertEqual(POLISH.candidates('', content), [])
        self.assertEqual(POLISH.candidates(self.after, self.after), [])


if __name__ == '__main__':
    unittest.main()
