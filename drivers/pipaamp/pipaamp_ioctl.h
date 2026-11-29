/*
 * pipaamp_ioctl.h - Public device interface and buffered IOCTL contract for pipaamp.sys
 * (Xiaomi Pad 6 / pipa quad Awinic AW88261 smart speaker amplifier driver).
 *
 * Usable from both kernel-mode drivers (<ntddk.h>/<wdf.h>) and user-mode tools
 * (<windows.h> + <winioctl.h>).
 */
#ifndef PIPAAMP_IOCTL_H
#define PIPAAMP_IOCTL_H

#define FILE_DEVICE_PIPAAMP             0x8422u

#define PIPAAMP_MAX_INSTANCES           4u
#define PIPAAMP_NT_SYMLINK_FMT          L"\\DosDevices\\PipaAmp%lu"
#define PIPAAMP_WIN32_PATH_FMT          L"\\\\.\\PipaAmp%lu"

/* {88261001-7069-4B74-9301-50495041414D} */
#define GUID_DEVINTERFACE_PIPA_AMP_INIT \
    { 0x88261001u, 0x7069u, 0x4B74u, { 0x93u, 0x01u, 0x50u, 0x49u, 0x50u, 0x41u, 0x41u, 0x4Du } }

#ifdef DEFINE_GUID
DEFINE_GUID(GUID_DEVINTERFACE_PIPA_AMP,
    0x88261001u, 0x7069u, 0x4B74u, 0x93u, 0x01u, 0x50u, 0x49u, 0x50u, 0x41u, 0x41u, 0x4Du);
#endif

typedef enum _PIPAAMP_STATE {
    PIPAAMP_STATE_UNINITIALIZED = 0,
    PIPAAMP_STATE_PROBE_FAILED  = 1,
    PIPAAMP_STATE_MUTED         = 2,
    PIPAAMP_STATE_ACTIVE        = 3
} PIPAAMP_STATE;

/*
 * IOCTL_PIPAAMP_GET_STATUS
 *   Output: PIPAAMP_STATUS (live chip ID, topology, ACF load state, SYSST/SYSINT, state).
 */
#define IOCTL_PIPAAMP_GET_STATUS \
    CTL_CODE(FILE_DEVICE_PIPAAMP, 0x800, METHOD_BUFFERED, FILE_ANY_ACCESS)

/*
 * IOCTL_PIPAAMP_SET_MUTE
 *   Input:  ULONG (0 = unmute/enable amp output, non-zero = hardware mute + amp power-down).
 *   Output: Optional PIPAAMP_STATUS reflecting updated hardware registers.
 */
#define IOCTL_PIPAAMP_SET_MUTE \
    CTL_CODE(FILE_DEVICE_PIPAAMP, 0x801, METHOD_BUFFERED, FILE_WRITE_ACCESS)

/*
 * IOCTL_PIPAAMP_REINIT
 *   Input:  None.
 *   Output: Optional PIPAAMP_STATUS after resetting, probing, and reloading ACF/fallback config.
 */
#define IOCTL_PIPAAMP_REINIT \
    CTL_CODE(FILE_DEVICE_PIPAAMP, 0x802, METHOD_BUFFERED, FILE_WRITE_ACCESS)

/*
 * IOCTL_PIPAAMP_READ_REG
 *   Input:  PIPAAMP_REG_IO (or ULONG/UCHAR register address 0x00..0x7F).
 *   Output: PIPAAMP_REG_IO receiving Reg and 16-bit big-endian Value (or single ULONG).
 */
#define IOCTL_PIPAAMP_READ_REG \
    CTL_CODE(FILE_DEVICE_PIPAAMP, 0x803, METHOD_BUFFERED, FILE_READ_ACCESS)

/*
 * IOCTL_PIPAAMP_SET_VOLUME
 *   Input:  ULONG volume attenuation in 0.125 dB steps (clamped to 0..0x03FF).
 *   Output: Optional PIPAAMP_STATUS if outputBufferLength >= sizeof(PIPAAMP_STATUS).
 */
#define IOCTL_PIPAAMP_SET_VOLUME \
    CTL_CODE(FILE_DEVICE_PIPAAMP, 0x804, METHOD_BUFFERED, FILE_WRITE_ACCESS)

typedef struct _PIPAAMP_STATUS {
    ULONG StructSize;       /* sizeof(PIPAAMP_STATUS) */
    ULONG Uid;              /* ACPI _UID (0..3) */
    ULONG Channel;          /* Audio channel index (0..3) */
    ULONG RxSlot;           /* TDM RX slot (0 or 1) */
    ULONG ResetGpio;        /* Active-high reset GPIO pin (144, 62, 6, 78) */
    ULONG I2cAddr;          /* 7-bit I2C address (0x34..0x37) */
    ULONG ChipId;           /* AW88261 ID reg 0x00 (expected 0x2013 or 0x2113) */
    ULONG AcfLoaded;        /* 1 if aw882xx_acf.bin verified and applied, 0 if fallback used */
    ULONG AcfRegCount;      /* Number of register writes applied during init */
    ULONG AmpState;         /* PIPAAMP_STATE */
    ULONG Muted;            /* 1 if muted / powered down, 0 if active */
    ULONG EnableSpeakerAmp; /* EnableSpeakerAmp registry setting (default 1) */
    ULONG SysSt;            /* Last AW88261 SYSST (reg 0x01) */
    ULONG IntStatus;        /* Last AW88261 SYSINT (reg 0x02) */
    ULONG SysCtrl;          /* Last AW88261 SYSCTRL (reg 0x04) */
    ULONG SysCtrl2;         /* Last AW88261 SYSCTRL2 (reg 0x05) */
    ULONG I2sCtrl1;         /* Last AW88261 I2SCTRL1 (reg 0x06) */
    ULONG I2sCtrl2;         /* Last AW88261 I2SCTRL2 (reg 0x07) */
    ULONG IrqCount;         /* Optional GpioInt interrupt count */
    ULONG LastI2cStatus;    /* Last NTSTATUS from SPB I2C transaction */
    ULONG CurrentVolAtten;  /* Current AW88261 SYSCTRL2[9:0] volume attenuation (0..0x03FF) */
    ULONG FaultRecoveries;  /* Bounded auto-recovery cycles triggered by fault IRQs */
} PIPAAMP_STATUS, *PPIPAAMP_STATUS;

typedef struct _PIPAAMP_REG_IO {
    ULONG Reg;              /* 8-bit register offset (0x00..0x7F) */
    ULONG Value;            /* 16-bit big-endian register value (0x0000..0xFFFF) */
} PIPAAMP_REG_IO, *PPIPAAMP_REG_IO;

#endif /* PIPAAMP_IOCTL_H */
