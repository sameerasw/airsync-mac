use super::*;

#[test]
fn announcements() {
    let a = Announcement::parse(
            "Microsoft::Basix::Dct::Channel::Class::Video,7,1,ScenarioId=appRemoting_X&ConsumerId=c-1&VideoSourceChannelFps=30",
        )
        .unwrap();
    assert_eq!(a.channel_type, Some(ChannelType::VideoTarget));
    assert_eq!(a.scenario_id(), Some("appRemoting_X"));
    assert_eq!(a.consumer_id(), Some("c-1"));
    assert_eq!(a.nano_channel_id, "7");

    let m = Announcement::parse("Microsoft::Basix::Dct::Channel::Class::Messaging,1,4,ScenarioId=DeviceConnection")
        .unwrap();
    assert_eq!(m.channel_type, Some(ChannelType::Message));
    assert!(m.consumer_id().is_none());

    assert!(Announcement::parse("only,two").is_err());
    assert_eq!(Announcement::parse("c,1,9").unwrap().channel_type, None);
}

#[test]
fn framing() {
    let f = frame(2, b"abc");
    assert_eq!(f, [2, 0, 0, 0, 3, 0, 0, 0, b'a', b'b', b'c']);
    assert_eq!(unframe(&f).unwrap(), (2, &b"abc"[..]));
    assert!(unframe(&f[..9]).is_err());
}

/// A link that counts the closes it is asked for.
#[derive(Default)]
struct Closes(std::sync::atomic::AtomicUsize);

impl ChannelLink for Closes {
    fn open(&self, _id: u16) -> Result<(), ChannelError> {
        Ok(())
    }
    fn send(&self, _id: u16, _mode: SendMode, _payload_type: u8, _body: Vec<u8>) -> Result<(), ChannelError> {
        Ok(())
    }
    fn close(&self, _id: u16) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
    fn max_payload(&self) -> usize {
        1000
    }
    fn send_queue_fill(&self) -> f64 {
        0.0
    }
    fn bandwidth_bps(&self) -> f64 {
        0.0
    }
}

#[test]
fn the_handles_of_one_channel_ask_for_its_close_once() {
    let link = Arc::new(Closes::default());
    let (_inbound_tx, inbound) = mpsc::unbounded_channel();
    let channel = RawChannel::new(7, Announcement::parse("c,7,4").unwrap(), link.clone(), inbound);
    let (first, second) = (channel.sender(), channel.sender());

    first.close();
    second.close();
    channel.close();

    assert_eq!(link.0.load(Ordering::Relaxed), 1);
}
