import { ConflictException, UnauthorizedException } from '@nestjs/common';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { AuthService } from './auth.service.js';

const bcryptMock = vi.hoisted(() => ({
  compare: vi.fn(),
  hash: vi.fn(),
}));

vi.mock('bcrypt', () => bcryptMock);

function createSubject() {
  const prisma = {
    usuario: {
      create: vi.fn(),
      findFirst: vi.fn(),
      findFirstOrThrow: vi.fn(),
    },
    usuario_negocio: { findMany: vi.fn() },
  };
  const jwtService = { signAsync: vi.fn().mockResolvedValue('signed-token') };
  const service = new AuthService(prisma as never, jwtService as never);
  return { service, prisma, jwtService };
}

describe('AuthService', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('registers a normalized user and returns a signed JWT', async () => {
    const { service, prisma, jwtService } = createSubject();
    prisma.usuario.findFirst.mockResolvedValue(null);
    prisma.usuario.create.mockResolvedValue({
      id: 'user-1',
      nombre: 'Ana Torres',
      correo: 'ana@example.com',
    });
    bcryptMock.hash.mockResolvedValue('password-hash');

    const result = await service.register({
      nombre: '  Ana Torres  ',
      correo: '  ANA@Example.COM ',
      password: 'Secret123!',
    });

    expect(prisma.usuario.findFirst).toHaveBeenCalledWith({
      where: { correo: 'ana@example.com' },
    });
    expect(bcryptMock.hash).toHaveBeenCalledWith('Secret123!', 10);
    expect(prisma.usuario.create).toHaveBeenCalledWith(
      expect.objectContaining({
        data: {
          nombre: 'Ana Torres',
          correo: 'ana@example.com',
          password_hash: 'password-hash',
        },
      }),
    );
    expect(jwtService.signAsync).toHaveBeenCalledWith(
      { sub: 'user-1', correo: 'ana@example.com', nombre: 'Ana Torres' },
      { jwtid: expect.any(String) },
    );
    expect(result).toEqual({
      accessToken: 'signed-token',
      usuario: {
        id: 'user-1',
        nombre: 'Ana Torres',
        correo: 'ana@example.com',
      },
      negocios: [],
    });
  });

  it('rejects registering an existing email without hashing a password', async () => {
    const { service, prisma } = createSubject();
    prisma.usuario.findFirst.mockResolvedValue({ id: 'existing-user' });

    await expect(
      service.register({
        nombre: 'Ana',
        correo: 'ana@example.com',
        password: 'Secret123!',
      }),
    ).rejects.toBeInstanceOf(ConflictException);
    expect(bcryptMock.hash).not.toHaveBeenCalled();
    expect(prisma.usuario.create).not.toHaveBeenCalled();
  });

  it('rejects login when the user does not exist or the password is invalid', async () => {
    const missing = createSubject();
    missing.prisma.usuario.findFirst.mockResolvedValue(null);
    await expect(
      missing.service.login({
        correo: 'missing@example.com',
        password: 'Secret123!',
      }),
    ).rejects.toBeInstanceOf(UnauthorizedException);

    const invalidPassword = createSubject();
    invalidPassword.prisma.usuario.findFirst.mockResolvedValue({
      id: 'user-1',
      nombre: 'Ana',
      correo: 'ana@example.com',
      password_hash: 'stored-hash',
    });
    bcryptMock.compare.mockResolvedValue(false);
    await expect(
      invalidPassword.service.login({
        correo: 'ana@example.com',
        password: 'wrong',
      }),
    ).rejects.toBeInstanceOf(UnauthorizedException);
    expect(invalidPassword.jwtService.signAsync).not.toHaveBeenCalled();
  });

  it('logs in and maps active business memberships', async () => {
    const { service, prisma } = createSubject();
    prisma.usuario.findFirst.mockResolvedValue({
      id: 'user-1',
      nombre: 'Ana',
      correo: 'ana@example.com',
      password_hash: 'stored-hash',
    });
    bcryptMock.compare.mockResolvedValue(true);
    prisma.usuario_negocio.findMany.mockResolvedValue([
      {
        negocio: {
          id: 'business-1',
          nombre: 'Inventix Demo',
          ruc: '20123456789',
          configuracion_negocio: { moneda: 'PEN' },
        },
        rol: {
          id: 'role-1',
          nombre: 'PROPIETARIO',
          nivel_jerarquia: 100,
          rol_permiso: [{ permiso: { clave: 'ia:decide' } }],
        },
      },
    ]);

    const result = await service.login({
      correo: ' ANA@EXAMPLE.COM ',
      password: 'Secret123!',
    });

    expect(result.accessToken).toBe('signed-token');
    expect(result.negocios).toEqual([
      {
        negocioId: 'business-1',
        nombre: 'Inventix Demo',
        ruc: '20123456789',
        rol: {
          id: 'role-1',
          nombre: 'PROPIETARIO',
          nivelJerarquia: 100,
          permisos: ['ia:decide'],
        },
        configuracion: { moneda: 'PEN' },
      },
    ]);
  });

  it('returns the current profile with its active businesses', async () => {
    const { service, prisma } = createSubject();
    prisma.usuario.findFirstOrThrow.mockResolvedValue({
      id: 'user-1',
      nombre: 'Ana',
      correo: 'ana@example.com',
      created_at: new Date('2026-01-01T00:00:00.000Z'),
    });
    prisma.usuario_negocio.findMany.mockResolvedValue([]);

    const result = await service.getProfile('user-1');

    expect(prisma.usuario.findFirstOrThrow).toHaveBeenCalledWith({
      where: { id: 'user-1', deleted_at: null },
      select: { id: true, nombre: true, correo: true, created_at: true },
    });
    expect(result.usuario.id).toBe('user-1');
    expect(result.negocios).toEqual([]);
  });
});
