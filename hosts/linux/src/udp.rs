//! A UDP socket that answers from the address it was reached at. A computer
//! often has several, and a phone ignores replies from any other.
use std::{io, mem, net::{Ipv6Addr, SocketAddrV6, UdpSocket}, os::fd::AsRawFd, ptr};

#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Path { pub peer: SocketAddrV6, pub local: Ipv6Addr }

pub struct Udp(UdpSocket);

#[repr(align(8))]
struct Control([u8; 64]);

impl Udp {
    /// IPv4 peers appear as mapped IPv6 addresses.
    pub fn bind(port: u16) -> io::Result<Self> {
        let s = UdpSocket::bind(("::", port))?;
        let k = socket2::SockRef::from(&s);
        let _ = k.set_send_buffer_size(4 << 20);
        let _ = k.set_recv_buffer_size(1 << 20);
        let on: libc::c_int = 1;
        // SAFETY: the option takes an int of this size.
        if unsafe { libc::setsockopt(s.as_raw_fd(), libc::IPPROTO_IPV6, libc::IPV6_RECVPKTINFO, (&raw const on).cast(), mem::size_of_val(&on) as _) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self(s))
    }

    pub fn receive(&self, buf: &mut [u8]) -> io::Result<(usize, Path)> {
        // SAFETY: every pointer is to a local that outlives the call; the
        // kernel sets the lengths that the CMSG macros check.
        unsafe {
            let mut from: libc::sockaddr_in6 = mem::zeroed();
            let mut control = Control([0; 64]);
            let mut part = libc::iovec { iov_base: buf.as_mut_ptr().cast(), iov_len: buf.len() };
            let mut m: libc::msghdr = mem::zeroed();
            m.msg_name = (&raw mut from).cast();
            m.msg_namelen = mem::size_of_val(&from) as _;
            m.msg_iov = &mut part;
            m.msg_iovlen = 1;
            m.msg_control = control.0.as_mut_ptr().cast();
            m.msg_controllen = control.0.len() as _;
            let n = libc::recvmsg(self.0.as_raw_fd(), &mut m, 0);
            if n < 0 { return Err(io::Error::last_os_error()) }
            let mut local = Ipv6Addr::UNSPECIFIED;
            let mut c = libc::CMSG_FIRSTHDR(&m);
            while !c.is_null() {
                if (*c).cmsg_level == libc::IPPROTO_IPV6 && (*c).cmsg_type == libc::IPV6_PKTINFO {
                    let i: libc::in6_pktinfo = ptr::read_unaligned(libc::CMSG_DATA(c).cast());
                    local = i.ipi6_addr.s6_addr.into();
                }
                c = libc::CMSG_NXTHDR(&m, c);
            }
            let peer = SocketAddrV6::new(from.sin6_addr.s6_addr.into(), u16::from_be(from.sin6_port), 0, from.sin6_scope_id);
            Ok((n as usize, Path { peer, local }))
        }
    }

    pub fn send(&self, data: &[u8], to: &Path) -> io::Result<()> {
        // SAFETY: as above; the control buffer has room for one in6_pktinfo.
        unsafe {
            let mut name: libc::sockaddr_in6 = mem::zeroed();
            name.sin6_family = libc::AF_INET6 as _;
            name.sin6_port = to.peer.port().to_be();
            name.sin6_addr.s6_addr = to.peer.ip().octets();
            name.sin6_scope_id = to.peer.scope_id();
            let mut control = Control([0; 64]);
            let mut part = libc::iovec { iov_base: data.as_ptr().cast_mut().cast(), iov_len: data.len() };
            let mut m: libc::msghdr = mem::zeroed();
            m.msg_name = (&raw mut name).cast();
            m.msg_namelen = mem::size_of_val(&name) as _;
            m.msg_iov = &mut part;
            m.msg_iovlen = 1;
            if !to.local.is_unspecified() {
                let info = libc::in6_pktinfo { ipi6_addr: libc::in6_addr { s6_addr: to.local.octets() }, ipi6_ifindex: 0 };
                let size = mem::size_of_val(&info) as u32;
                m.msg_control = control.0.as_mut_ptr().cast();
                m.msg_controllen = libc::CMSG_SPACE(size) as _;
                let c = libc::CMSG_FIRSTHDR(&m);
                (*c).cmsg_level = libc::IPPROTO_IPV6;
                (*c).cmsg_type = libc::IPV6_PKTINFO;
                (*c).cmsg_len = libc::CMSG_LEN(size) as _;
                ptr::write_unaligned(libc::CMSG_DATA(c).cast(), info);
            }
            if libc::sendmsg(self.0.as_raw_fd(), &m, 0) < 0 { return Err(io::Error::last_os_error()) }
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// All of 127.0.0.0/8 is this computer, so .2 is a second address.
    #[test]
    fn answers_from_the_address_that_was_called() {
        let s = Udp::bind(0).unwrap();
        let port = s.0.local_addr().unwrap().port();
        for (from, to) in [("127.0.0.1:0", "127.0.0.2"), ("[::1]:0", "::1")] {
            let phone = UdpSocket::bind(from).unwrap();
            phone.connect((to, port)).unwrap(); // drops anything from elsewhere
            phone.set_read_timeout(Some(std::time::Duration::from_secs(2))).unwrap();
            phone.send(b"hello").unwrap();
            let mut b = [0; 64];
            let (n, path) = s.receive(&mut b).unwrap();
            assert_eq!(&b[..n], b"hello");
            s.send(b"back", &path).unwrap();
            let n = phone.recv(&mut b).unwrap();
            assert_eq!(&b[..n], b"back");
        }
    }
}
