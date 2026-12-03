import gleam/list
import test_support/expect

import watershed/channel
import watershed/or_map_kernel
import watershed/p2p

pub fn mv_register_is_eligible_test() -> Nil {
  p2p.validate(channel.MvRegisterChannel)
  |> expect.to_equal(Ok(channel.MvRegisterChannel))
}

fn channel_cases() -> List(#(channel.ChannelType, Bool)) {
  [
    #(channel.MapChannel, False),
    #(channel.CounterChannel, False),
    #(channel.PnCounterChannel, True),
    #(channel.GCounterChannel, True),
    #(channel.LwwRegisterChannel, True),
    #(channel.LwwMapChannel, True),
    #(channel.MvRegisterChannel, True),
    #(channel.OrMapChannel, True),
    #(channel.OrSetChannel, True),
    #(channel.GSetChannel, True),
    #(channel.TwoPSetChannel, True),
    #(channel.RegisterMapChannel, False),
    #(channel.ClaimsChannel, False),
    #(channel.TaskManagerChannel, False),
    #(channel.PactMapChannel, False),
    #(channel.JsonOtChannel, False),
    #(channel.DirectoryChannel, False),
    #(channel.FifoWorkQueueChannel, False),
    #(channel.SequenceCrdtChannel, True),
    #(channel.RichTextOtChannel, False),
    #(channel.TextCrdtChannel, True),
  ]
}

fn unsupported_types() -> List(channel.ChannelType) {
  channel_cases()
  |> list.filter_map(fn(entry) {
    let #(channel_type, supported) = entry
    case supported {
      True -> Error(Nil)
      False -> Ok(channel_type)
    }
  })
}

fn supported_inits() -> List(channel.ChannelInit) {
  [
    channel.InitPnCounter,
    channel.InitGCounter,
    channel.InitLwwRegister,
    channel.InitLwwMap,
    channel.InitMvRegister,
    channel.InitOrMap(or_map_kernel.TallyMode),
    channel.InitOrMap(or_map_kernel.RegisterMode),
    channel.InitOrMap(or_map_kernel.OrSetMode),
    channel.InitOrMap(or_map_kernel.MvRegisterMode),
    channel.InitOrSet,
    channel.InitGSet,
    channel.InitTwoPSet,
    channel.InitSequenceCrdt,
    channel.InitTextCrdt,
  ]
}

pub fn every_channel_has_an_explicit_p2p_eligibility_test() -> Nil {
  channel_cases() |> list.length |> expect.to_equal(21)
  channel_cases()
  |> list.filter(fn(entry) { entry.1 })
  |> list.length
  |> expect.to_equal(11)
  channel_cases()
  |> list.each(fn(entry) {
    let #(channel_type, supported) = entry
    channel.supports_p2p(channel_type) |> expect.to_equal(supported)
  })
}

pub fn typed_root_constructors_cover_every_eligible_kind_test() -> Nil {
  [
    p2p.pn_counter_root() |> p2p.kind_type,
    p2p.g_counter_root() |> p2p.kind_type,
    p2p.lww_register_root() |> p2p.kind_type,
    p2p.lww_map_root() |> p2p.kind_type,
    p2p.mv_register_root() |> p2p.kind_type,
    p2p.or_map_root(or_map_kernel.TallyMode) |> p2p.kind_type,
    p2p.or_map_root(or_map_kernel.RegisterMode) |> p2p.kind_type,
    p2p.or_map_root(or_map_kernel.OrSetMode) |> p2p.kind_type,
    p2p.or_map_root(or_map_kernel.MvRegisterMode) |> p2p.kind_type,
    p2p.or_set_root() |> p2p.kind_type,
    p2p.g_set_root() |> p2p.kind_type,
    p2p.two_p_set_root() |> p2p.kind_type,
    p2p.sequence_crdt_root() |> p2p.kind_type,
    p2p.text_crdt_root() |> p2p.kind_type,
  ]
  |> expect.to_equal([
    channel.PnCounterChannel,
    channel.GCounterChannel,
    channel.LwwRegisterChannel,
    channel.LwwMapChannel,
    channel.MvRegisterChannel,
    channel.OrMapChannel,
    channel.OrMapChannel,
    channel.OrMapChannel,
    channel.OrMapChannel,
    channel.OrSetChannel,
    channel.GSetChannel,
    channel.TwoPSetChannel,
    channel.SequenceCrdtChannel,
    channel.TextCrdtChannel,
  ])
}

pub fn unsupported_channel_types_are_rejected_test() -> Nil {
  unsupported_types()
  |> list.each(fn(channel_type) {
    p2p.validate(channel_type)
    |> expect.to_equal(Error(p2p.UnsupportedChannel(channel_type)))
  })
}

pub fn unsupported_create_paths_are_rejected_test() -> Nil {
  [
    channel.InitMap,
    channel.InitCounter,
    channel.InitRegisterMap,
    channel.InitClaims,
    channel.InitTaskManager,
    channel.InitPactMap,
    channel.InitJsonOt,
    channel.InitDirectory,
    channel.InitFifoWorkQueue,
    channel.InitRichTextOt,
  ]
  |> list.each(fn(init) {
    p2p.validate_create(init)
    |> expect.to_equal(Error(p2p.UnsupportedChannel(channel.init_type(init))))
  })
}

pub fn eligible_boundary_paths_are_accepted_test() -> Nil {
  supported_inits()
  |> list.each(fn(init) {
    let channel_type = channel.init_type(init)
    p2p.validate(channel_type) |> expect.to_equal(Ok(channel_type))
    p2p.validate_create(init) |> expect.to_equal(Ok(init))
  })
}
