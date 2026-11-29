import { expect, it } from 'vitest';
import { billPaymentRefusal } from './bill-payment';

it('accepts full and partial bill receipts but refuses a combined rent and bill amount', () => {
  expect(billPaymentRefusal(1500, '2000.25')).toBeNull();
  expect(billPaymentRefusal(2000.25, '2000.25')).toBeNull();
  expect(billPaymentRefusal(52000.25, '2000.25')).toContain('Only ₹2,000.25 is due for electricity and charges');
  expect(billPaymentRefusal(50000, '0.00')).toContain('Mark rent received separately');
  expect(billPaymentRefusal(2000, 'unavailable')).toContain('could not be checked');
});
