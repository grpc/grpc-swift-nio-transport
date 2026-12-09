/*
 * Copyright 2026, gRPC Authors All rights reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import Foundation
import GRPCCore
import GRPCNIOTransportCore
import GRPCNIOTransportHTTP2Posix
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

struct UnixDomainSocketCredentialsTests {
  /// Runs a single RPC against `service` on a plaintext server bound to `address`.
  @available(gRPCSwiftNIOTransport 2.13, *)
  private func runRPC(
    against service: HelloWorldService,
    boundTo address: GRPCNIOTransportCore.SocketAddress,
    target: @Sendable (GRPCNIOTransportCore.SocketAddress) throws -> any ResolvableTarget
  ) async throws {
    try await self.runRPC(
      against: service,
      on: .http2NIOPosix(address: address, transportSecurity: .plaintext),
      target: target
    )
  }

  /// Runs a single RPC against `service` on a plaintext server that's handed `descriptor`, a
  /// listening socket, rather than binding one itself.
  @available(gRPCSwiftNIOTransport 2.13, *)
  private func runRPC(
    against service: HelloWorldService,
    listeningOn descriptor: CInt,
    target: @Sendable (GRPCNIOTransportCore.SocketAddress) throws -> any ResolvableTarget
  ) async throws {
    try await self.runRPC(
      against: service,
      // gRPC takes ownership of the descriptor, so the test must not close it.
      on: .http2NIOPosix(listeningSocketDescriptor: Int(descriptor), transportSecurity: .plaintext),
      target: target
    )
  }

  @available(gRPCSwiftNIOTransport 2.13, *)
  private func runRPC(
    against service: HelloWorldService,
    on transport: HTTP2ServerTransport.Posix,
    target: @Sendable (GRPCNIOTransportCore.SocketAddress) throws -> any ResolvableTarget
  ) async throws {
    try await withGRPCServer(transport: transport, services: [service]) { server in
      let listeningAddress = try #require(try await server.listeningAddress)

      try await withGRPCClient(
        transport: .http2NIOPosix(
          target: try target(listeningAddress),
          transportSecurity: .plaintext
        )
      ) { client in
        _ = try await HelloWorld.Client(wrapping: client).sayHello(HelloRequest(name: "World"))
      }
    }
  }

  @Test("Peer credentials describe the connecting process over a Unix domain socket")
  @available(gRPCSwiftNIOTransport 2.13, *)
  func credentialsOverUnixDomainSocket() async throws {
    // Unique per run so that concurrent runs, and a socket file left behind by a crashed one,
    // don't collide.
    let path = "/tmp/uds-peer-credentials-test-\(UUID().uuidString)"
    defer { unlink(path) }

    try await self.runRPC(
      against: self.expectingThisProcess(),
      boundTo: .unixDomainSocket(path: path),
      target: { _ in .unixDomainSocket(path: path) }
    )
  }

  @Test("Peer credentials are unavailable over TCP")
  @available(gRPCSwiftNIOTransport 2.13, *)
  func credentialsAreUnavailableOverTCP() async throws {
    try await self.runRPC(
      against: self.expectingNoCredentials(),
      boundTo: .ipv4(host: "127.0.0.1", port: 0),
      target: { address in
        let ipv4 = try #require(address.ipv4)
        return .ipv4(address: ipv4.host, port: ipv4.port)
      }
    )
  }

  /// A service that checks the peer credentials it's called with describe this process, which
  /// the client runs in.
  @available(gRPCSwiftNIOTransport 2.13, *)
  private func expectingThisProcess() -> HelloWorldService {
    HelloWorldService { request, context in
      let posixContext = try #require(
        context.transportSpecific as? HTTP2ServerTransport.Posix.Context
      )
      let credentials = try #require(posixContext.unixDomainSocketCredentials)

      #expect(credentials.processID == UnixDomainSocketCredentials.ProcessID(rawValue: getpid()))
      #expect(credentials.userID == UnixDomainSocketCredentials.UserID(rawValue: geteuid()))
      #expect(credentials.groupID == UnixDomainSocketCredentials.GroupID(rawValue: getegid()))

      return HelloResponse(message: "Hello, \(request.name)!")
    }
  }

  /// A service that checks it's called with no peer credentials.
  @available(gRPCSwiftNIOTransport 2.13, *)
  private func expectingNoCredentials() -> HelloWorldService {
    HelloWorldService { request, context in
      let posixContext = try #require(
        context.transportSpecific as? HTTP2ServerTransport.Posix.Context
      )
      #expect(posixContext.unixDomainSocketCredentials == nil)

      return HelloResponse(message: "Hello, \(request.name)!")
    }
  }

  @Test(
    "Peer credentials describe the connecting process on a Unix domain socket handed over as a descriptor"
  )
  @available(gRPCSwiftNIOTransport 2.13, *)
  func credentialsOverUnixDomainSocketDescriptor() async throws {
    let path = "/tmp/uds-peer-credentials-test-\(UUID().uuidString)"
    defer { unlink(path) }
    let descriptor = try ListeningSocket.unixDomainSocket(path: path)

    try await self.runRPC(
      against: self.expectingThisProcess(),
      listeningOn: descriptor,
      target: { _ in .unixDomainSocket(path: path) }
    )
  }

  @Test("Peer credentials are unavailable on a TCP socket handed over as a descriptor")
  @available(gRPCSwiftNIOTransport 2.13, *)
  func credentialsAreUnavailableOverTCPDescriptor() async throws {
    let descriptor = try ListeningSocket.loopbackTCP()

    try await self.runRPC(
      against: self.expectingNoCredentials(),
      listeningOn: descriptor,
      target: { address in
        let ipv4 = try #require(address.ipv4)
        return .ipv4(address: ipv4.host, port: ipv4.port)
      }
    )
  }
}

/// Listening sockets created outside gRPC, as a process that binds its own socket and hands the
/// descriptor to the transport would.
private enum ListeningSocket {
  struct SetupError: Error, CustomStringConvertible {
    var description: String
  }

  #if canImport(Glibc) || canImport(Musl)
  private static let streamType = CInt(SOCK_STREAM.rawValue)
  #else
  private static let streamType = SOCK_STREAM
  #endif

  /// A socket bound to `path` and listening.
  static func unixDomainSocket(path: String) throws -> CInt {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
      throw SetupError(description: "The socket path is too long.")
    }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
      raw.copyBytes(from: bytes)
      raw[bytes.count] = 0
    }
    return try self.listening(family: AF_UNIX, address: &address)
  }

  /// A TCP socket bound to an ephemeral port on the IPv4 loopback address and listening.
  static func loopbackTCP() throws -> CInt {
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(0).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return try self.listening(family: AF_INET, address: &address)
  }

  private static func listening<Address>(family: CInt, address: inout Address) throws -> CInt {
    let descriptor = socket(family, self.streamType, 0)
    guard descriptor != -1 else {
      throw SetupError(description: "Couldn't create a socket: errno \(errno).")
    }
    let bound = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(descriptor, $0, socklen_t(MemoryLayout<Address>.size))
      }
    }
    guard bound == 0, listen(descriptor, 128) == 0 else {
      let code = errno
      close(descriptor)
      throw SetupError(description: "Couldn't bind and listen: errno \(code).")
    }
    return descriptor
  }
}
