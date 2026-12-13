import {test} from 'node:test'
import {equal,deepEqual} from 'node:assert/strict'
import {subtotal} from '../src/pricing.js'
import {shipping} from '../src/shipping.js'
import {enabled} from '../src/features.js'
import {checkout} from '../src/checkout.js'

test('gross',()=>equal(subtotal(125,3),375))
test('below threshold',()=>equal(shipping(4999),500))
test('at threshold',()=>equal(shipping(5000),0))
test('composed totals',()=>{equal(checkout(125,3),875);equal(checkout(1000,5),5000)})
test('both modules enabled once',()=>deepEqual([...enabled].sort(),['pricing','shipping']))
