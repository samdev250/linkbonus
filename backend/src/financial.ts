export const minor = (value: unknown): bigint => BigInt(String(value ?? 0));

export const amount = (value: bigint): string => {
  const sign = value < 0n ? '-' : '';
  const abs = value < 0n ? -value : value;
  return `${sign}${abs / 100n}.${String(abs % 100n).padStart(2, '0')}`;
};

export const parseAmountMinor = (value: unknown, allowZero = false): bigint | null => {
  const amountText = String(value ?? '').trim();
  if (!/^(?:0|[1-9]\d*)(?:\.\d{1,2})?$/.test(amountText)) return null;
  const [whole, fraction = ''] = amountText.split('.');
  const amountMinor = BigInt(whole) * 100n + BigInt(fraction.padEnd(2, '0'));
  return (allowZero ? amountMinor >= 0n : amountMinor > 0n)
    && amountMinor <= 9223372036854775807n
    ? amountMinor
    : null;
};

export const sumMinor = (values: unknown[]): bigint =>
  values.reduce<bigint>((sum, value) => sum + minor(value), 0n);
