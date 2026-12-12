# Лабораторна робота № 3. Розгортання програмного забезпечення

Кроскомпіляція U-Boot, Linux і BusyBox для ARMv7 та завантаження Linux із BusyBox у QEMU на машині `virt`.

- `setup-ubuntu.sh` готує інструменти в Ubuntu x86-64.
- `build-lab3.sh` збирає U-Boot `v2019.07` із серією патчів `130450`, Linux із гілки `linux-4.19.y` і BusyBox із гілки `1_31_stable`. Параметр скрипта задає каталог для результатів.
- `verify-qemu.py` запускає зібрані образи, перевіряє консоль і записує журнал завантаження.
- `artifacts/` містить завантажувач, ядро, DTB, конфігурацію, BusyBox та образ `initramfs`. Контрольні суми записані у `artifacts/SHA256SUMS`.
- `sources/` містить архіви використаних ревізій вихідних кодів. `versions.txt` містить ідентифікатори ревізій та версії кроскомпіляторів.

У VirtualBox під’єднайте каталог `Lab3` як спільну папку з іменем `lab3`. Команди виконуються в Ubuntu.

```bash
sudo mkdir -p /mnt/lab3
sudo mount -t vboxsf -o uid="$(id -u)",gid="$(id -g)" lab3 /mnt/lab3
cd /mnt/lab3
bash setup-ubuntu.sh
bash build-lab3.sh /mnt/lab3
python3 verify-qemu.py
```

Для проміжної збірки використовується файлова система Ubuntu, щоб зберегти символічні посилання та права доступу. Типовий робочий каталог `~/.cache/ak2-lab3` можна змінити через `LAB3_WORK_DIR`.

Ручний запуск QEMU з каталогу `artifacts`.

```bash
qemu-system-arm -kernel zImage -initrd rootfs.cpio.gz \
    -machine virt -nographic -m 512 \
    --append 'root=/dev/ram0 rw console=ttyAMA0,115200 mem=512M'
```
