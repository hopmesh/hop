import {transportIcon} from '../src/demoFormat';

test('LoRa transport has its own glyph', () => {
  expect(transportIcon('lora')).toBe('M');
});
