import {test} from 'node:test'
import {equal} from 'node:assert/strict'
import {subtotal, total} from '../src/index.js'

test('gross', () => equal(subtotal(5, 7), 35))
test('bulk', () => equal(total(25, 10), 225))
test('boundary', () => { equal(total(11, 9), 99); equal(total(1, 11), 10) })
