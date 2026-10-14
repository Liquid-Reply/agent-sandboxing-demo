"""Order pricing for the webshop."""

BULK_THRESHOLD = 10      # items
BULK_DISCOUNT = 0.10     # 10 % off
VAT_RATE = 0.19


def subtotal(unit_price: float, quantity: int) -> float:
    """Net price for `quantity` items, with the bulk discount from 10 items on."""
    total = unit_price * quantity
    if quantity > BULK_THRESHOLD:
        total *= 1 - BULK_DISCOUNT
    return round(total, 2)


def gross(unit_price: float, quantity: int) -> float:
    """Price including VAT."""
    return round(subtotal(unit_price, quantity) * (1 + VAT_RATE), 2)
