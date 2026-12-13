use checkout::{total, subtotal};

#[test]
fn gross() { assert_eq!(subtotal(5, 7), 35); }
#[test]
fn bulk() { assert_eq!(total(25, 10), 225); }
#[test]
fn boundary() { assert_eq!(total(11, 9), 99); assert_eq!(total(1, 11), 10); }
