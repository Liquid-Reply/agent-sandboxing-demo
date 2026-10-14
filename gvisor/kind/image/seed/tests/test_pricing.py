import unittest

from pricing import gross, subtotal


class SubtotalTest(unittest.TestCase):
    def test_no_discount_below_threshold(self):
        self.assertEqual(subtotal(5.00, 9), 45.00)

    def test_discount_from_ten_items(self):
        self.assertEqual(subtotal(5.00, 10), 45.00)

    def test_discount_above_threshold(self):
        self.assertEqual(subtotal(5.00, 20), 90.00)


class GrossTest(unittest.TestCase):
    def test_vat_on_discounted_price(self):
        self.assertEqual(gross(5.00, 10), 53.55)


if __name__ == "__main__":
    unittest.main()
