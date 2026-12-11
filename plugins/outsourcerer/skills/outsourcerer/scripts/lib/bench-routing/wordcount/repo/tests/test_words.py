import sys, os, unittest
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from words import top_words


class T(unittest.TestCase):
    def test_case_and_punct(self):
        self.assertEqual(top_words("The cat. the CAT, the dog!", 2), [("the", 3), ("cat", 2)])

    def test_ties_alpha(self):
        self.assertEqual(top_words("b a c", 2), [("a", 1), ("b", 1)])

    def test_apostrophe(self):
        self.assertEqual(top_words("don't don't stop", 1), [("don't", 2)])


if __name__ == "__main__":
    unittest.main()
