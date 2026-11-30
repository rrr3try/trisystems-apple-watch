"""Exercise the shipped TriSystems exporter and decode its output with WorkoutKit."""

from __future__ import annotations

import platform
import shutil
import subprocess
from pathlib import Path

import pytest


USERSCRIPT = Path(__file__).resolve().parents[1] / "scripts/trisystems_apple_watch.user.js"


def run_userscript(assertions: str, *args: Path) -> None:
    node = shutil.which("node")
    if node is None:
        pytest.skip("Node.js is required to execute the userscript")
    # Expose the actual browser functions without starting the DOM observer.
    script, startup = USERSCRIPT.read_text(encoding="utf-8").split("\n    attach();", 1)
    assert "new MutationObserver" in startup
    result = subprocess.run(
        [node, "-", *args],
        input=script + """
        return { groupRows, measure, strengthPlan, workoutFile };
        }
        const assert = require('node:assert/strict');
        globalThis.location = { origin: 'https://app.trisystems.ru' };
        globalThis.crypto = require('node:crypto').webcrypto;
        const { groupRows, measure, strengthPlan, workoutFile } = triSystemsAppleWatch();
        const step = (value, repeat = 1, hr = null, note = '', unit = 's') =>
            ({ goal: { unit, value }, repeat, hr, note });
        """ + assertions,
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    assert result.returncode == 0, result.stderr


def test_clock_duration_accepts_minutes_suffix() -> None:
    run_userscript("""
        const goal = { unit: 's', value: 150 };
        assert.deepEqual(measure('2:30 мин'), goal);
        assert.deepEqual(measure('2:30'), goal);
        assert.throws(() => measure('2:99 мин'), /Не удалось прочитать/);
    """)


def test_repeat_grouping_requires_unique_section_total() -> None:
    run_userscript("""
        const rows = [step(24, 2), step(28), step(17, 3), step(41)];
        const groups = groupRows(rows, { unit: 's', value: 278 }, 'Тестовые интервалы');
        assert.deepEqual(groups, [
            { repeat: 2, steps: rows.slice(0, 2) },
            { repeat: 3, steps: rows.slice(2) },
        ]);
        const ambiguous = [step(30, 2), step(30), step(30, 2), step(30)];
        assert.throws(() => groupRows(ambiguous, { unit: 's', value: 210 }, 'Тестовые интервалы'),
                      /не дают однозначного итога/);
    """)


def test_strength_plan_preserves_sets_recovery_and_warmup() -> None:
    run_userscript("""
        const squat = { name: 'Тестовый присед', sets: 3, dose: '7' };
        const plank = { name: 'Тестовая планка', sets: 2, dose: '17 с на каждую сторону' };
        const card = {
            name: 'Тестовая силовая', rest: '2 мин', mobility: [],
            cardio: { name: 'Лёгкое кардио', dose: '6–9 мин', options: ['Бег'] },
            ramp: { count: 2, instruction: 'Тестовое примечание для двух разминочных подходов' },
            groups: [
                { name: 'Основная часть', exercises: [squat] },
                { name: 'Кор', rest: '37 с', exercises: [plank] },
            ],
        };
        const [prep, main, core] = strengthPlan(card, new Set()).phases;
        const [cardio, reminder] = prep.groups.map(group => group.steps[0]);
        assert.deepEqual(cardio.goal, { unit: 'open' });
        assert.match(cardio.note, /6–9 мин/);
        assert.deepEqual(reminder.goal, { unit: 'open' });
        assert.equal(reminder.note, card.ramp.instruction);

        const sequence = steps => steps.map(({ purpose, goal }) => [purpose, goal.unit, goal.value]);
        const reps = ['work', 'open', undefined];
        const hold = ['work', 's', 17];
        const squatSteps = main.groups[0].steps;
        const plankSteps = core.groups[0].steps;
        assert.deepEqual(sequence(squatSteps), [reps, ['recovery', 's', 120], reps, ['recovery', 's', 120], reps]);
        assert.deepEqual(squatSteps.filter(s => s.purpose === 'work').map(s => s.note),
                         ['1/3 · Тестовый присед · 7 повт.', '2/3 · Тестовый присед · 7 повт.', '3/3 · Тестовый присед · 7 повт.']);
        assert.deepEqual(sequence(plankSteps), [hold, hold, ['recovery', 's', 37], hold, hold]);
        assert.deepEqual(plankSteps.filter(s => s.purpose === 'work').map(s => s.note.split(' · ').at(-1)),
                         ['сторона 1/2', 'сторона 2/2', 'сторона 1/2', 'сторона 2/2']);

        const [selectedPrep, selectedMain, selectedCore] = strengthPlan(card, new Set([squat])).phases;
        assert.equal(selectedPrep.groups.length, 1);
        const selectedSteps = selectedMain.groups[0].steps;
        assert.deepEqual(sequence(selectedSteps.slice(0, 2)), [reps, reps]);
        assert.match(selectedSteps[0].note, /^Разминка 1[/]2 · Тестовый присед/);
        assert.match(selectedSteps[1].note, /^Разминка 2[/]2 · Тестовый присед/);
        assert.deepEqual(selectedSteps.slice(2), squatSteps);
        assert.deepEqual(selectedCore.groups[0].steps, plankSteps);
    """)


def test_bookmark_downloads_known_card_with_routing_prefix() -> None:
    run_userscript("""
        const element = textContent => ({ textContent });
        const duration = element('4:17');
        const heading = {
            ...element('Основная часть'),
            nextElementSibling: duration,
            parentElement: { nextElementSibling: {
                lastElementChild: element('Пульс'),
                nextElementSibling: { children: [
                    element(''), { children: [duration, element('111–129 уд/мин')] },
                ] },
            } },
        };
        const title = element('Тестовый бег / пример');
        const date = element('28 февраля');
        const pulse = { ...element('Пульс'), getAttribute: () => 'true' };
        const card = {
            querySelector: selector => ({
                '[id="alert-dialog-modal-title"] h6': title,
                '[data-testid="reschedule-trigger"]': date,
            })[selector],
            querySelectorAll: selector => ({
                '[role="tab"]': [pulse],
                section: [{ querySelector: () => heading }],
                p: [{ ...element('Общее время'), nextElementSibling: duration }],
            })[selector],
        };
        const calendarButton = {
            getAttribute: () => 'Открыть ' + title.textContent,
            parentElement: { matches: () => false, querySelectorAll: () => [element('Бег')] },
        };
        const filenames = [];
        globalThis.document = {
            querySelectorAll: selector => selector === 'button[aria-label]' ? [calendarButton] : [card],
            body: { append: () => {} },
            createElement(tag) {
                assert.equal(tag, 'a');
                return { click() { filenames.push(this.download); }, remove() {} };
            },
        };
        globalThis.window = { alert: message => assert.fail(message) };
        const schedule = setTimeout;
        globalThis.setTimeout = (...args) => schedule(...args).unref();
        triSystemsAppleWatch(true).then(() => {
            assert.deepEqual(filenames, ['TriSystems - Тестовый бег - пример · 28 февраля.workout']);
        });
    """)


def test_workoutkit_decodes_exported_workout(tmp_path: Path) -> None:
    macos = platform.mac_ver()[0]
    if not macos or int(macos.split(".")[0]) < 15:
        pytest.skip("Native WorkoutKit verification requires macOS 15 or newer")
    xcrun = shutil.which("xcrun")
    if xcrun is None:
        pytest.skip("Apple xcrun is unavailable")
    swift = subprocess.run([xcrun, "--find", "swift"], capture_output=True, timeout=10)
    if swift.returncode != 0:
        pytest.skip("Apple Swift toolchain is unavailable")

    workout = tmp_path / "Intervals.workout"
    strength = tmp_path / "Strength.workout"
    run_userscript("""
        const fs = require('node:fs');
        const phase = (name, steps, value, unit = 's') =>
            ({ name, groups: groupRows(steps, { value, unit }, name) });
        const plan = { name: 'Тестовые интервалы', phases: [
            phase('Разминка', [step(253, 1, [111, 129])], 253),
            phase('Тестовые интервалы', [step(17, 3, null, 'Тестовый отрезок'),
                                step(41, 1, [116, 133], 'Тестовое восстановление')], 174),
            phase('Дистанция', [step(275, 1, [131, 149], '', 'm')], 275, 'm'),
            phase('Заминка', [step(253, 1, [111, 129])], 253),
        ] };
        const strength = { name: 'Тестовая силовая', phases: [{ name: 'Тестовый присед', groups: [{
            repeat: 1, steps: [
                { goal: { unit: 'open' }, note: 'Тестовый присед — 7 повторов', purpose: 'work' },
                { goal: { unit: 's', value: 47 }, note: 'Пауза', purpose: 'recovery' },
                { goal: { unit: 'open' }, note: 'Тестовый присед — 6 повторов', purpose: 'work' },
            ],
        }] }] };
        async function writePlans() {
            fs.writeFileSync(process.argv[2], await workoutFile(plan, 37, 3));
            fs.writeFileSync(process.argv[3], await workoutFile(strength, 50, 2));
        }
        writePlans();
    """, workout, strength)

    source = tmp_path / "Verify.swift"
    source.write_text("""
import Foundation
import WorkoutKit

func checkWorkout(_ path: String, _ expected: CustomWorkout) throws {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let plan = try WorkoutPlan(from: data)
    guard plan.workout == .custom(expected) else {
        print("Decoded workout does not match the native model: \\(plan.workout)")
        exit(1)
    }
}

let easy = WorkoutStep(goal: .time(253, .seconds), alert: .heartRate(111...129))
let sprint = WorkoutStep(goal: .time(17, .seconds), displayName: "Тестовый отрезок")
let recovery = WorkoutStep(goal: .time(41, .seconds), alert: .heartRate(116...133),
                           displayName: "Тестовое восстановление")
let distance = WorkoutStep(goal: .distance(275, .meters), alert: .heartRate(131...149),
                           displayName: "Дистанция")
let running = CustomWorkout(activity: .running, location: .outdoor, displayName: "Тестовые интервалы",
                            warmup: easy, blocks: [
    IntervalBlock(steps: [IntervalStep(.work, step: sprint), IntervalStep(.recovery, step: recovery)],
                  iterations: 3),
    IntervalBlock(steps: [IntervalStep(.work, step: distance)], iterations: 1),
], cooldown: easy)
let strength = CustomWorkout(activity: .traditionalStrengthTraining, location: .indoor,
                             displayName: "Тестовая силовая", blocks: [
    IntervalBlock(steps: [
        IntervalStep(.work, step: WorkoutStep(goal: .open, displayName: "Тестовый присед — 7 повторов")),
        IntervalStep(.recovery, step: WorkoutStep(goal: .time(47, .seconds), displayName: "Пауза")),
        IntervalStep(.work, step: WorkoutStep(goal: .open, displayName: "Тестовый присед — 6 повторов")),
    ], iterations: 1),
])
do {
    try checkWorkout(CommandLine.arguments[1], running)
    try checkWorkout(CommandLine.arguments[2], strength)
} catch {
    print("WorkoutKit could not decode an exported workout: \\(error)")
    exit(1)
}
""", encoding="utf-8")
    result = subprocess.run(
        [xcrun, "swift", "-module-cache-path", str(tmp_path / "swift-cache"), source, workout, strength],
        capture_output=True,
        text=True,
        timeout=90,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
