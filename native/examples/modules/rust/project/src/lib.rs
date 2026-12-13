mod pricing;
pub fn total(unit: u32, count: u32) -> u32 { pricing::subtotal(unit, count) }
