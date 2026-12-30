/**
 * @jest-environment jsdom
 */

import $ from 'jquery'

jest.mock('../../js/app', () => ({}))
jest.mock('../../js/socket', () => ({
  subscribeChannel: () => ({ onError: () => {}, on: () => {} })
}))

describe('submitting the form', () => {
  let request

  beforeEach(() => {
    jest.resetModules()
    document.body.innerHTML = `
      <section data-page="contract-verification">
        <form action="/verify_smart_contract/contract_verifications">
          <input id="smart_contract_address_hash" name="address_hash" value="0x01">
          <button id="loading" class="d-none"></button>
          <button data-button-loading="animation" data-submit-button>Verify</button>
        </form>
      </section>`
    $('body').off()
    $.post = jest.fn(() => {
      request = $.Deferred()
      return request.promise()
    })
    // run the document ready callbacks at once
    $.fn.init.prototype.ready = function (callback) { callback(); return this }
    jest.doMock('jquery', () => $)
    require('../../js/pages/verification_form')
  })

  const submit = () => $('[data-submit-button]').trigger('click')
  const error = () => $('[data-selector="submit-error"]')
  const isLoading = () => !$('#loading').hasClass('d-none')

  test('keeps loading until the result is received if the request is accepted', () => {
    submit()
    request.resolve()

    expect(isLoading()).toBe(true)
    expect(error().length).toBe(0)
  })

  test('shows the message and stops loading if the request is rejected', () => {
    submit()
    expect(isLoading()).toBe(true)
    request.reject({ status: 429, responseJSON: { message: 'Too many requests' } })

    expect(isLoading()).toBe(false)
    expect(error().text()).toBe('Too many requests')

    submit()
    expect(isLoading()).toBe(true)
    expect(error().length).toBe(0)
  })
})
