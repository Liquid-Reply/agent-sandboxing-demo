from pricing import gross, subtotal


def test_no_discount_below_threshold():
    assert subtotal(5.00, 9) == 45.00


def test_discount_from_ten_items():
    assert subtotal(5.00, 10) == 45.00


def test_discount_above_threshold():
    assert subtotal(5.00, 20) == 90.00


def test_vat_on_discounted_price():
    assert gross(5.00, 10) == 53.55
