# frozen_string_literal: true

# SPDX-FileCopyrightText: Copyright (c) 2018-2026 Yegor Bugayenko
# SPDX-License-Identifier: MIT

require 'glogin/codec'
require_relative 'test__helper'
require_relative '../objects/bounces'
require_relative '../objects/hex'
require_relative '../objects/lists'
require_relative '../objects/lanes'
require_relative '../objects/campaigns'

class BouncesTest < Minitest::Test
  def test_deactives_recipients
    skip('It is live test')
    owner = random_owner
    list = Lists.new(owner: owner, pgsql: t_pgsql).add
    list.recipients.add('test@mailanes.com')
    Bounces.new(
      'pop.secureserver.net',
      995,
      'reply@mailanes.com',
      '--',
      GLogin::Codec.new('--'),
      pgsql: t_pgsql
    ).fetch
  end

  def test_deactives_recipients_with_fake_pop
    owner = random_owner
    list = Lists.new(owner: owner, pgsql: t_pgsql).add
    recipient = list.recipients.add('test@mailanes.com')
    lane = Lanes.new(owner: owner, pgsql: t_pgsql).add
    campaign = Campaigns.new(owner: owner, pgsql: t_pgsql).add(list, lane)
    Deliveries.new(pgsql: t_pgsql).add(campaign, lane.letters.add, recipient)
    codec = GLogin::Codec.new('some key')
    msg = FakeMsg.new(recipient, codec)
    Bounces.new([msg], 995, '', '', codec, pgsql: t_pgsql).fetch
    assert_predicate(recipient, :bounced?)
  end

  def test_processes_repeated_bounce
    owner = random_owner
    list = Lists.new(owner: owner, pgsql: t_pgsql).add
    recipient = list.recipients.add('test@mailanes.com')
    lane = Lanes.new(owner: owner, pgsql: t_pgsql).add
    campaign = Campaigns.new(owner: owner, pgsql: t_pgsql).add(list, lane)
    deliveries = Deliveries.new(pgsql: t_pgsql)
    deliveries.add(campaign, lane.letters.add, recipient).bounce
    recipient.toggle
    delivery = deliveries.add(campaign, lane.letters.add, recipient)
    codec = GLogin::Codec.new('some key')
    tbot = Tbot::Fake.new
    Bounces.new([FakeMsg.new(recipient, codec)], 995, '', '', codec, pgsql: t_pgsql).fetch(tbot: tbot)
    assert_equal(2, tbot.sent.count)
    assert_includes(tbot.sent.first, 'has already been bounced once')
    assert_includes(tbot.sent.first, "[\"#{list.title}\"](https://www.mailanes.com/list?id=#{list.id})")
    assert_predicate(delivery, :bounced?)
    refute_predicate(recipient, :active?)
    assert_includes(recipient.deliveries.first.details, 'Unrecognized SMTP delivery bounced back:')
  end

  def test_marks_only_the_identified_delivery
    owner = random_owner
    list = Lists.new(owner: owner, pgsql: t_pgsql).add
    lane = Lanes.new(owner: owner, pgsql: t_pgsql).add
    campaign = Campaigns.new(owner: owner, pgsql: t_pgsql).add(list, lane)
    codec = GLogin::Codec.new('some key')
    [false, true].each do |subject|
      recipient = list.recipients.add("bounce-#{subject}@mailanes.com")
      deliveries = Deliveries.new(pgsql: t_pgsql)
      identified = deliveries.add(campaign, lane.letters.add, recipient)
      later = deliveries.add(campaign, lane.letters.add, recipient)
      msg = FakeMsg.new(recipient, codec, delivery: identified, subject: subject)
      Bounces.new([msg], 995, '', '', codec, pgsql: t_pgsql).fetch
      assert_predicate(identified, :bounced?)
      refute_predicate(later, :bounced?)
      refute_predicate(recipient, :active?)
    end
  end

  def test_matches_wrapped_recipient_header_delivery_id
    assert_wrapped_delivery(false, "\n")
  end

  def test_matches_wrapped_subject_delivery_id
    assert_wrapped_delivery(true, "\n")
  end

  def test_matches_crlf_wrapped_recipient_header_delivery_id
    assert_wrapped_delivery(false, "\r\n")
  end

  def test_matches_crlf_wrapped_subject_delivery_id
    assert_wrapped_delivery(true, "\r\n")
  end

  def assert_wrapped_delivery(subject, newline)
    owner = random_owner
    list = Lists.new(owner: owner, pgsql: t_pgsql).add
    recipient = list.recipients.add('wrapped@mailanes.com')
    lane = Lanes.new(owner: owner, pgsql: t_pgsql).add
    campaign = Campaigns.new(owner: owner, pgsql: t_pgsql).add(list, lane)
    wrong = Deliveries.new(pgsql: t_pgsql).add(campaign, lane.letters.add, recipient)
    letter = lane.letters.add
    id = "#{wrong.id}1".to_i
    t_pgsql.exec(
      'INSERT INTO delivery (id, campaign, letter, recipient) VALUES ($1, $2, $3, $4)',
      [id, campaign.id, letter.id, recipient.id]
    )
    identified = Delivery.new(id: id, pgsql: t_pgsql)
    codec = GLogin::Codec.new('some key')
    msg = FakeMsg.new(recipient, codec, delivery: identified, subject: subject, wrap: newline)
    Bounces.new([msg], 995, '', '', codec, pgsql: t_pgsql).fetch
    assert_equal([true, false], [identified.bounced?, wrong.bounced?])
    refute_predicate(recipient, :active?)
  ensure
    identified&.delete
  end

  def test_rejects_a_delivery_of_another_recipient
    owner = random_owner
    list = Lists.new(owner: owner, pgsql: t_pgsql).add
    recipient = list.recipients.add('first@mailanes.com')
    other = list.recipients.add('second@mailanes.com')
    lane = Lanes.new(owner: owner, pgsql: t_pgsql).add
    campaign = Campaigns.new(owner: owner, pgsql: t_pgsql).add(list, lane)
    delivery = Deliveries.new(pgsql: t_pgsql).add(campaign, lane.letters.add, other)
    codec = GLogin::Codec.new('some key')
    msg = FakeMsg.new(recipient, codec, delivery: delivery)
    Bounces.new([msg], 995, '', '', codec, pgsql: t_pgsql).fetch
    assert_predicate(recipient, :active?)
    refute_predicate(delivery, :bounced?)
  end

  class FakeMsg
    def initialize(recipient, codec, delivery: nil, subject: false, wrap: nil)
      @recipient = recipient
      @codec = codec
      @delivery = delivery
      @subject = subject
      @wrap = wrap
    end

    def pop
      sign = Hex::FromText.new(@codec.encrypt(@recipient.id.to_s)).to_s
      if @delivery
        prefix = @subject ? 'Subject: MAILANES:' : 'X-Mailanes-Recipient: '
        id = @delivery.id.to_s
        id = "#{id[0...-1]}=#{@wrap}#{id[-1]}" if @wrap
        return "#{prefix}#{@recipient.id}:#{sign}:#{id}"
      end
      [
        "X-Mailanes-Recipient: #{@recipient.id}:there+is+some+garbage",
        "X-Mailanes-Recipient: #{@recipient.id}:#{sign[0..31]}=",
        "#{sign[32..]}=3D=3D",
        'How are you doing?'
      ].join("\n")
    end

    def delete
      # nothing
    end

    def unique_id
      '1'
    end
  end
end
