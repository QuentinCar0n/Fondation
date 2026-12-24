//! Amounts of the usage pages (`MobileUsageScreen.usd`, `compact`).

/// Cents of an amount, half to even from its shortest decimal form, as the number formatter of
/// Apple does (0.075 gives 8 cents, though the double is a little under).
fn cents(amount: f64) -> u128 {
    let text = format!("{amount}");
    let (whole, part) = text.split_once('.').unwrap_or((&text, ""));
    let digits = format!("{whole}{part:0<2}");
    let cut = whole.len() + 2;
    let kept: u128 = digits[..cut].parse().unwrap_or(0);
    let rest = &digits[cut..];
    let up = match rest.chars().next() {
        Some(c) if c > '5' => true,
        Some('5') => rest[1..].bytes().any(|b| b != b'0') || kept % 2 == 1,
        _ => false,
    };
    kept + u128::from(up)
}

/// "$1,234.50", in the format of the United States whatever the device.
#[uniffi::export]
pub fn usage_usd(amount: f64) -> String {
    let cents = cents(if amount.is_finite() {
        amount.abs()
    } else {
        0.0
    });
    let whole = (cents / 100).to_string();
    let mut grouped = String::new();
    for (i, c) in whole.chars().enumerate() {
        if i > 0 && (whole.len() - i).is_multiple_of(3) {
            grouped.push(',');
        }
        grouped.push(c);
    }
    let sign = if amount < 0.0 && cents > 0 { "-" } else { "" };
    format!("{sign}${grouped}.{:02}", cents % 100)
}

/// "12.3%" of a share between 0 and 1.
pub(super) fn percent(share: f64) -> String {
    format!("{:.1}%", share * 100.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dollars_have_two_decimals_and_groups() {
        assert_eq!(usage_usd(0.0), "$0.00");
        assert_eq!(usage_usd(12.345), "$12.34");
        assert_eq!(usage_usd(0.075), "$0.08");
        assert_eq!(usage_usd(2.999), "$3.00");
        assert_eq!(usage_usd(1_234_567.8), "$1,234,567.80");
        assert_eq!(usage_usd(-3.5), "-$3.50");
        assert_eq!(usage_usd(-0.001), "$0.00");
    }
}
