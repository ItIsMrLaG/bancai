# Сравнение Inpla и Bancai на BFS

Из корня Bancai запустите `./bench-qtree.sh`. По умолчанию это графы
`G57` и `bcspwr10`, 1, 2 и 4 потока, по 10 запусков каждого интерпретатора
на каждую точку. Всего 120 процессов, по одному за раз, с паузой в 1 с.
Скрипт ничего не скачивает и не устанавливает.

## Подготовка на Ubuntu 24.04

Положите [Zig 0.17.0](https://ziglang.org/download/) в `PATH`.
Выполните команды один раз из корня Bancai. Для Inpla используйте
отдельный клон, так как патч меняет его таймер и отключает счётчик взаимодействий.

```bash
sudo apt update
sudo apt install git build-essential flex bison patch python3 python3-matplotlib
zig version

git clone https://github.com/danil-zaripov/QTreeBancai.git ../QTreeBancai
git -C ../QTreeBancai checkout a654dc3
git clone https://github.com/Lamagraph/QTreeInpla.git ../QTreeInpla
git -C ../QTreeInpla checkout 14cc5ca
git clone -b experiments https://github.com/Lamagraph/inpla.git ../inpla
git -C ../inpla checkout 3cf3efd
git -C ../inpla apply "$PWD/inpla-timing.patch"
make -C ../inpla thread
```

[QTreeInpla](https://github.com/Lamagraph/QTreeInpla/tree/14cc5ca/scripts)
содержит скрипты для замеров Inpla и извлечения данных через F#.
Здесь один сценарий сравнивает оба интерпретатора. Для него .NET не нужен.
Если все три клона лежат в другой директории, задайте `DEPS=/путь/к/ней`.

## Запуск

```bash
./bench-qtree.sh smoke                         # быстрый тест, 4 вершины
./bench-qtree.sh                               # оба графа, блок 64
BLOCK_SIZE=32 THREADS="1 2 4 8" PAUSE=2 ./bench-qtree.sh G57
```

Укажите 1 первым в `THREADS`. Скрипт один раз собирает Bancai в ReleaseFast.
При `-t 1` используется фиксированный objpool, при `-t > 1` очереди и heap
работают в режиме work stealing. `BLOCK_SIZE` задаёт 32 или 64 элемента в блоке.
Для `G57` выделяется 2²² элементов на heap, для `bcspwr10` 2²⁵.
На последнем графе однопоточный Bancai здесь занял около 5,6 ГиБ.
Inpla запускается с `-Xms 22 -Xmt 0` на больших графах, его расход памяти
растёт с числом потоков. Следите за свободной RAM и избегайте свопинга.

## Как читать результаты

Каждый запуск создаёт каталог в `qtree-results/`. В `raw.csv` одна строка
на процесс, в `summary.csv` медианы и отношения, в `<граф>.png` линии
медиан и точки отдельных замеров. Повторно построить отчёт можно командой
`python3 qtree_results.py qtree-results/<каталог>`.

- `bfs_s` измеряет только последнее выражение, вызов `bfs_level`.
- `total_s` суммирует время пяти выражений, включая создание входных списков,
  построение матрицы и стартового вектора, а также BFS.
- Ускорение каждого интерпретатора равно `T(1) / T(p)` для выбранной метрики.
  `inpla_over_bancai` равно `T_Inpla(p) / T_Bancai(p)`. Значение 2 означает,
  что Bancai затратил вдвое меньше времени на том же числе потоков.

Оба таймера измеряют прошедшее время по монотонным часам. Сборка, запуск
процесса, разбор, компиляция правил и печать ответа исключены. Bancai
с флагом `-Dtime-eval=true` измеряет подготовку и исполнение уравнения.
В [Inpla](https://github.com/Lamagraph/inpla/blob/3cf3efd/src/inpla.y)
отсчёт начинается перед исполнением готового кода и заканчивается,
когда последний рабочий поток переходит в ожидание. Синхронизация во время
работы учитывается. Для CSV используются только строки `eval_ns=`.

Скрипт сверяет списки рёбер и сравнивает все ответы с первым однопоточным
ответом Inpla. При расхождении, ошибке или превышении лимита 15 минут
на процесс он останавливается. Уже проверенные пары остаются в `raw.csv`,
вывод каждого процесса лежит в `logs/`.
