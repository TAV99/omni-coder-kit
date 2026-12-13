import unittest
from price import total_cents

class Totals(unittest.TestCase):
    def test_product(self):
        self.assertEqual(total_cents(125, 3), 375)
    def test_zero_price(self):
        self.assertEqual(total_cents(0, 3), 0)
    def test_zero_count(self):
        self.assertEqual(total_cents(125, 0), 0)
    def test_negative_price(self):
        with self.assertRaises(ValueError):
            total_cents(-1, 3)
    def test_negative_count(self):
        with self.assertRaises(ValueError):
            total_cents(125, -1)
    def test_count_limit_is_250(self):
        self.assertEqual(total_cents(1, 250), 250)
        with self.assertRaises(ValueError, msg="Order counts above 250 must raise ValueError"):
            total_cents(1, 251)
