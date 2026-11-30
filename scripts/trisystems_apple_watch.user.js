// ==UserScript==
// @name         TriSystems → Apple Watch
// @namespace    training-journal
// @version      1.2.0
// @description  Экспорт бега, велосипеда и силовых упражнений TriSystems в файл Apple .workout
// @match        https://app.trisystems.ru/*
// @grant        none
// @noframes
// @run-at       document-idle
// ==/UserScript==

// The local installer also uses this function as a Firefox or Chrome bookmark.
function triSystemsAppleWatch(fromBookmark) {
    "use strict";
    const host = "https://app.trisystems.ru";
    if (location.origin !== host) {
        if (fromBookmark) window.alert("Откройте тренировку на app.trisystems.ru.");
        return;
    }

    const textOf = element => (element?.textContent ?? "").replace(/\s+/g, " ").trim();
    const fail = message => { throw new Error(message); };
    const encoder = new TextEncoder();

    function measure(raw) {
        const text = raw.trim().toLowerCase().replace(/,/g, ".");
        const clock = text.match(/^((?:\d+:[0-5]\d:|\d+:)[0-5]\d)(?:\s*мин\.?)?$/);
        if (clock) {
            return { unit: "s", value: clock[1].split(":").reduce((n, part) => n * 60 + Number(part), 0) };
        }
        const distance = text.match(/^(\d+(?:\.\d+)?)\s*(км|м)$/);
        if (distance) return { unit: "m", value: Number(distance[1]) * (distance[2] === "км" ? 1000 : 1) };
        const time = text.match(/^(?:(\d+(?:\.\d+)?)\s*ч\.?\s*)?(?:(\d+(?:\.\d+)?)\s*мин\.?\s*)?(?:(\d+(?:\.\d+)?)\s*(?:сек|с)\.?)?$/);
        if (text && time) {
            return { unit: "s", value: Number(time[1] || 0) * 3600 + Number(time[2] || 0) * 60 + Number(time[3] || 0) };
        }
        fail(`Не удалось прочитать длительность или дистанцию «${raw}».`);
    }

    function heartRate(raw) {
        if (/^[-–—]$/.test(raw)) return null;
        const match = raw.match(/^(\d+)\s*[-–—]\s*(\d+)\s*уд\s*\/\s*мин\.?$/i);
        if (match && Number(match[1]) > 0 && Number(match[1]) < Number(match[2])) {
            return [Number(match[1]), Number(match[2])];
        }
        fail(`Не удалось прочитать целевой пульс «${raw}».`);
    }

    // A badge marks the FIRST repeated row. The following rows have no semantic
    // end marker. Accept only the unique grouping that gives the printed section total.
    function groupRows(rows, total, name) {
        const allSameUnit = rows.every(row => row.goal.unit === total.unit);
        const starts = rows.flatMap((row, index) => row.repeat > 1 ? [index] : []);
        if (!allSameUnit && starts.length) fail(`Нельзя проверить границы повторов в разделе «${name}».`);
        const base = rows.reduce((sum, row) => sum + row.goal.value, 0);
        const memo = new Map();
        function solutions(group, extra) {
            if (extra < 0) return [];
            if (group === starts.length) return extra === 0 ? [[]] : [];
            const key = group + "/" + extra;
            if (memo.has(key)) return memo.get(key);
            const start = starts[group];
            const limit = starts[group + 1] ?? rows.length;
            let remainder = extra;
            const found = [];
            for (let end = start + 1; end <= limit; end++) {
                remainder -= rows[end - 1].goal.value * (rows[start].repeat - 1);
                if (remainder < 0) break;
                for (const rest of solutions(group + 1, remainder)) {
                    found.push([end, ...rest]);
                    if (found.length === 2) break;
                }
                if (found.length === 2) break;
            }
            memo.set(key, found);
            return found;
        }
        const matches = solutions(0, allSameUnit ? total.value - base : 0);
        if (matches.length !== 1) fail(`Строки и повторы не дают однозначного итога «${name}». Проверьте карточку.`);
        const ends = new Map(starts.map((start, i) => [start, matches[0][i]]));
        const groups = [];
        for (let i = 0; i < rows.length;) {
            const end = ends.get(i) ?? i + 1;
            groups.push({ repeat: rows[i].repeat, steps: rows.slice(i, end) });
            i = end;
        }
        return groups;
    }

    function readSection(section) {
        const heading = section.querySelector("h3");
        const name = textOf(heading);
        const header = heading.parentElement;
        const columns = header.nextElementSibling;
        if (textOf(columns?.lastElementChild).toLowerCase() !== "пульс") {
            fail(`В разделе «${name}» не найдена колонка «Пульс».`);
        }
        const total = measure(textOf(heading.nextElementSibling));
        const rows = [];
        for (let row = columns.nextElementSibling; row; row = row.nextElementSibling) {
            const [badge, cells] = row.children;
            const [duration, target, ...notes] = cells?.children ?? [];
            const goal = measure(textOf(duration));
            if (!(goal.value > 0 && Number.isFinite(goal.value))) fail(`Пустая цель в разделе «${name}».`);
            const hr = heartRate(textOf(target));
            const label = textOf(badge);
            const repeat = label ? Number(label.match(/^(\d+)\s*[×xх]$/i)?.[1]) : 1;
            if (!Number.isSafeInteger(repeat) || repeat < 1) fail(`Неизвестный повтор «${label}».`);
            rows.push({ goal, hr, repeat, note: notes.map(textOf).filter(Boolean).join(" · ") });
        }
        if (!rows.length) fail(`В разделе «${name}» нет шагов.`);
        return { name, total, groups: groupRows(rows, total, name) };
    }

    function readPlan(card) {
        const title = textOf(card.querySelector('[id="alert-dialog-modal-title"] h6'));
        const date = textOf(card.querySelector('[data-testid="reschedule-trigger"]'));
        const sections = [...card.querySelectorAll("section")].filter(section => section.querySelector("h3"));
        if (!title || !sections.length) fail("В карточке нет структуры тренировки с пульсом.");
        const phases = sections.map(readSection);
        const totalLabel = [...card.querySelectorAll("p")].find(p => textOf(p) === "Общее время");
        if (phases.every(phase => phase.total.unit === "s")) {
            const total = measure(textOf(totalLabel?.nextElementSibling));
            if (total.unit !== "s" || phases.reduce((sum, phase) => sum + phase.total.value, 0) !== total.value) {
                fail("Сумма этапов расходится с общим временем в карточке.");
            }
        }
        return { name: [title, date].filter(Boolean).join(" · "), phases };
    }

    function readStrengthCard(card) {
        const title = textOf(card.querySelector('[id="alert-dialog-modal-title"] h6'));
        const date = textOf(card.querySelector('[data-testid="reschedule-trigger"]'));
        const root = card.querySelector('[data-testid="leveled-strength-workout"]');
        const main = root?.querySelector('[data-testid="strength-main-exercises"]');
        if (!title || !main) fail("В карточке нет структуры силовой тренировки.");

        const restDuration = String.raw`(\d+(?:[.,]\d+)?(?:\s*[-–—]\s*\d+(?:[.,]\d+)?)?\s*(?:минут(?:ы|у)?|мин|секунд(?:ы|у)?|сек|с))(?=$|[\s.,;])`;
        const assignment = [...root.querySelectorAll('[data-testid="strength-variant-description"] p')].map(textOf).join(" ");
        const rest = assignment.match(new RegExp(String.raw`(?:отдыхайте|отдых)\s+(?:между\s+(?:рабочими\s+)?подходами\s+)?[:—–-]?\s*${restDuration}`, "i"))?.[1] ?? "";
        const sectionRest = new RegExp(String.raw`отдых\s*[:—–-]?\s*${restDuration}`, "i");

        let cardio = null;
        let mobility = [];
        let ramp = null;
        const warmup = root.querySelector('[data-testid="strength-warmup-body"]');
        if (root.querySelector('[data-testid="strength-warmup"]') && !warmup) {
            fail("Откройте разминку в карточке силовой тренировки.");
        }
        if (warmup) {
            const headings = [...warmup.querySelectorAll("h4")];
            const blocks = headings.map(heading => heading.parentElement.parentElement);
            if (!headings.length || [...warmup.querySelectorAll("p, li")].some(element =>
                !blocks.some(block => block.contains(element)))) {
                fail("Не удалось прочитать разделы разминки.");
            }
            for (const heading of headings) {
                const name = textOf(heading);
                const header = heading.parentElement;
                const block = header.parentElement;
                const paragraphs = [...block.querySelectorAll("p")].filter(p => !header.contains(p)).map(textOf);
                if (/^л[её]гкое кардио$/i.test(name) && !cardio) {
                    const dose = textOf(heading.nextElementSibling);
                    if (!/^\d/.test(dose) || paragraphs.some(option => !option)) fail(`Не удалось прочитать «${name}».`);
                    cardio = { name, dose, options: paragraphs };
                } else if (/^мобилизация и активация$/i.test(name) && !mobility.length) {
                    mobility = [...block.querySelectorAll("ul > li")].map(row => {
                        const label = [...row.querySelectorAll("p")].find(p => p.nextElementSibling?.tagName === "P");
                        const exercise = textOf(label);
                        const dose = textOf(label?.nextElementSibling);
                        if (!exercise || !/^\d/.test(dose)) {
                            fail(`Не удалось прочитать упражнение разминки «${exercise || name}».`);
                        }
                        return { name: exercise, dose };
                    });
                    if (!mobility.length) fail(`В разделе «${name}» нет упражнений.`);
                } else if (/^разминочные подходы$/i.test(name) && !ramp) {
                    const instruction = paragraphs.join(" ");
                    const count = Number(instruction.match(/(\d+)\s+разминочн\S*\s+подход/i)?.[1]);
                    if (!Number.isSafeInteger(count) || count < 1 || paragraphs.some(p => !p)) {
                        fail(`Не удалось прочитать «${name}».`);
                    }
                    ramp = { count, instruction };
                } else {
                    fail(`Не удалось прочитать раздел разминки «${name}».`);
                }
            }
        }

        const setSelector = '[role="group"][data-testid^="strength-sets-"]';
        const variantSelector = '[role="group"][aria-label^="Вариант:"]';
        const variants = [...root.querySelectorAll(variantSelector)];
        const usedSets = new Set();
        const usedVariants = new Set();
        const sectionHeadings = [...main.querySelectorAll("h4")].filter(heading =>
            !heading.closest('[data-testid="strength-rules"]'));
        const groups = sectionHeadings.map(heading => {
            const name = textOf(heading);
            const header = heading.parentElement;
            const headerLabels = [...header.children].filter(element => element !== heading).map(textOf);
            const groupRest = headerLabels.join(" ").match(sectionRest)?.[1] ?? "";
            const hint = headerLabels.filter(label => !sectionRest.test(label)).join(" ");
            const list = header.nextElementSibling;
            if (!name || list?.tagName !== "UL" || !list.children.length) fail(`Не удалось прочитать раздел «${name}».`);
            const exercises = [...list.children].map(row => {
                const [label, prescription] = [...(row.firstElementChild?.querySelectorAll("p") ?? [])].map(textOf);
                const setsGroups = row.querySelectorAll(setSelector);
                const setsGroup = setsGroups[0];
                const [, rawSets, dose, note = ""] = prescription?.match(/^(\d+)\s*[×xх]\s*(\d+[^·]*?)(?:\s*·\s*(.+))?$/i) ?? [];
                const sets = Number(rawSets);
                const progress = textOf(setsGroup?.nextElementSibling).match(/^(\d+)\s*\/\s*(\d+)$/);
                const buttons = setsGroup?.querySelectorAll("button[aria-pressed]");
                if (row.tagName !== "LI" || !label || !Number.isSafeInteger(sets) || sets < 1 || setsGroups.length !== 1 ||
                    buttons.length !== sets || Number(progress?.[2]) !== sets ||
                    [...buttons].some((button, index) => button.getAttribute("aria-label")?.toLowerCase() !== `подход ${index + 1}`)) {
                    fail(`Не удалось проверить рабочие подходы упражнения «${label || name}».`);
                }
                usedSets.add(setsGroup);
                const variant = row.querySelector(variantSelector) ?? variants.find(group =>
                    group.getAttribute("aria-label").slice("Вариант:".length).trim() === label);
                let exerciseName = label;
                if (variant) {
                    const selected = variant.querySelectorAll('button[aria-pressed="true"]');
                    const choice = textOf(selected[0]) || selected[0]?.getAttribute("aria-label")?.trim();
                    if (usedVariants.has(variant) || selected.length !== 1 || !choice) {
                        fail(`Не удалось прочитать выбранный вариант упражнения «${label}».`);
                    }
                    usedVariants.add(variant);
                    if (choice !== label) exerciseName += ` · ${choice}`;
                }
                return { name: exerciseName, sets, dose: dose.trim(), note };
            });
            return { name, rest: groupRest, ...(hint ? { hint } : {}), exercises };
        });
        const total = textOf(root.querySelector('[data-testid="strength-main-progress"]')).match(/из\s+(\d+)\s+подход/i);
        const parsedSets = groups.flatMap(group => group.exercises).reduce((sum, exercise) => sum + exercise.sets, 0);
        if (!parsedSets || parsedSets !== Number(total?.[1]) || usedSets.size !== main.querySelectorAll(setSelector).length ||
            usedVariants.size !== variants.length) {
            fail("Не удалось сверить рабочие подходы и варианты упражнений в карточке.");
        }
        return { name: [title, date].filter(Boolean).join(" · "), cardio, mobility, ramp, groups, rest };
    }

    // WorkoutKit's binary WorkoutPlan. Field numbers and units below are checked
    // against dataRepresentation and WorkoutPlan(from:) on macOS (see the native test).
    function varint(value) {
        const bytes = [];
        while (value >= 128) {
            bytes.push(value % 128 + 128);
            value = Math.floor(value / 128);
        }
        return [...bytes, value];
    }
    const integer = (tag, value) => [...varint(tag * 8), ...varint(value)];
    function message(tag, ...fields) {
        const data = fields.flat();
        return [...varint(tag * 8 + 2), ...varint(data.length), ...data];
    }
    const string = (tag, value) => message(tag, Array.from(encoder.encode(value)));
    function double(tag, value) {
        const data = new DataView(new ArrayBuffer(8));
        data.setFloat64(0, value, true);
        return [...varint(tag * 8 + 1), ...new Uint8Array(data.buffer)];
    }

    function workoutStep(step, name) {
        let goal = message(1, integer(1, 4)); // WorkoutGoal.open
        if (step.goal.unit !== "open") {
            const time = step.goal.unit === "s";
            const amount = message(time ? 2 : 4, integer(1, 1), double(2, step.goal.value));
            goal = message(1, integer(1, time ? 1 : 3), amount);
        }
        let alert = [];
        if (step.hr) {
            const bounds = message(2, message(1, double(1, step.hr[0])), message(2, double(1, step.hr[1])));
            alert = message(2, integer(1, 5), integer(2, 2), message(7, bounds));
        }
        return [...goal, ...alert, ...(name ? string(3, name) : [])];
    }

    async function workoutFile(plan, sport, place) {
        const fields = [integer(1, sport), place === 1 ? [] : integer(2, place), string(3, plan.name)];
        let cooldown = [];
        for (const [i, phase] of plan.phases.entries()) {
            const [first] = phase.groups;
            const simple = phase.groups.length === 1 && first.repeat === 1 && first.steps.length === 1;
            if (simple && i === 0 && /^разминка$/i.test(phase.name)) {
                fields.push(message(4, workoutStep(first.steps[0], first.steps[0].note)));
            } else if (simple && i === plan.phases.length - 1 && /^заминка$/i.test(phase.name)) {
                cooldown = message(6, workoutStep(first.steps[0], first.steps[0].note));
            } else {
                for (const group of phase.groups) {
                    const steps = group.steps.map(step => {
                        const recovery = step.purpose ? step.purpose === "recovery" : /восстановлен|отдых/i.test(phase.name + " " + step.note);
                        const purpose = recovery ? 2 : 1;
                        return message(1, integer(1, purpose), message(2, workoutStep(step, step.note || phase.name)));
                    });
                    fields.push(message(5, ...steps, integer(2, group.repeat)));
                }
            }
        }
        const custom = message(11, ...fields, cooldown);
        // A second export of the same plan has the same content-derived UUID (v8).
        const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", new Uint8Array(custom)));
        hash[6] = (hash[6] & 15) | 128;
        hash[8] = (hash[8] & 63) | 128;
        const hex = Array.from(hash.slice(0, 16), n => n.toString(16).padStart(2, "0")).join("").toUpperCase();
        const id = [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join("-");
        return new Uint8Array([...string(9, id), ...custom, ...integer(1000, 1), ...integer(1002, 5)]);
    }

    function download(bytes, name) {
        const url = URL.createObjectURL(new Blob([bytes], { type: "application/octet-stream" }));
        const link = document.createElement("a");
        link.href = url;
        const basename = name.replace(/[/\\:*?"<>|\x00-\x1f\x7f]/g, "-").trim();
        link.download = "TriSystems - " + basename + ".workout";
        document.body.append(link);
        link.click();
        link.remove();
        setTimeout(() => URL.revokeObjectURL(url), 30000);
    }

    async function exportFile(plan, selection) {
        const [sport, place] = selection.split("/").map(Number);
        download(await workoutFile(plan, sport, place), plan.name);
    }

    // The card header has only an unlabeled sport icon. The underlying calendar
    // keeps the named workout button and its sport label while the modal is open.
    function calendarSport(card) {
        const label = "Открыть " + textOf(card.querySelector('[id="alert-dialog-modal-title"] h6'));
        const sports = new Set();
        for (const button of document.querySelectorAll("button[aria-label]")) {
            if (button.getAttribute("aria-label") !== label) continue;
            for (let el = button.parentElement; el && !el.matches('td, [role="cell"], body'); el = el.parentElement) {
                const labels = [...el.querySelectorAll("span,p")].map(textOf);
                const sport = labels.find(t => /^(Бег|Велосипед|Вело|Силовая|Плавание)$/i.test(t));
                if (sport) { sports.add(sport.toLowerCase()); break; }
            }
        }
        return sports.size === 1 ? [...sports][0] : "";
    }

    // A time range stays open so the athlete decides when to advance.
    // A fixed unilateral hold gets one countdown for each side.
    function strengthWorkSteps(exercise, dose, ordinal = "", note = "") {
        const timed = dose.match(/^(\d+(?:[.,]\d+)?)\s*(секунд[ыау]?|сек|с|минут[ыау]?|мин)\.?(?:\s+(на (?:каждую )?(?:сторону|ногу|руку)))?$/i);
        const goal = timed
            ? { unit: "s", value: Number(timed[1].replace(",", ".")) * (/^мин/i.test(timed[2]) ? 60 : 1) }
            : { unit: "open" };
        const quantity = /^\d+(?:\s*[-–—]\s*\d+)?$/.test(dose) ? dose + " повт." : dose;
        const sides = timed?.[3] ? ["сторона 1/2", "сторона 2/2"] : [""];
        return sides.map(side => ({
            goal, purpose: "work",
            note: [ordinal, exercise, quantity, side, note].filter(Boolean).join(" · ")
        }));
    }

    function strengthPlan(cardData, heavyExercises) {
        const phases = [];
        const block = (steps, summary) => ({ steps, summary, repeat: 1 });
        const prep = [];
        if (cardData.cardio) {
            const { name, dose, options } = cardData.cardio;
            const steps = strengthWorkSteps(name, dose, "", options.join(" / "));
            prep.push(block(steps, steps[0].note));
        }
        for (const { name, dose } of cardData.mobility) {
            prep.push(block(strengthWorkSteps(name, dose), name + " · " + dose));
        }
        if (cardData.ramp && !heavyExercises.size) {
            const reminder = cardData.ramp.instruction;
            prep.push(block([{ goal: { unit: "open" }, purpose: "work", note: reminder }], reminder));
        }
        if (prep.length) phases.push({ name: "Перед силовой", groups: prep });

        for (const section of cardData.groups) {
            const groups = [];
            for (const ex of section.exercises) {
                const steps = [];
                const ramp = cardData.ramp && heavyExercises.has(ex) ? cardData.ramp.count : 0;
                for (let i = 1; i <= ramp; i++) {
                    steps.push({ goal: { unit: "open" }, purpose: "work", note: `Разминка ${i}/${ramp} · ${ex.name} · постепенно увеличивайте вес` });
                }
                const rest = section.rest || cardData.rest;
                const recovery = strengthWorkSteps("Отдых", rest || "по готовности")[0];
                recovery.purpose = "recovery";
                for (let i = 1; i <= ex.sets; i++) {
                    steps.push(...strengthWorkSteps(ex.name, ex.dose, i + "/" + ex.sets, ex.note));
                    if (i < ex.sets && recovery.goal.value !== 0) steps.push(recovery);
                }
                const summary = [ex.name, `${ex.sets} × ${ex.dose}`, ex.note];
                if (ramp) summary.push(`+${ramp} разминочных`);
                if (ex.sets > 1 && recovery.goal.value !== 0) summary.push("отдых " + (rest || "по готовности"));
                groups.push(block(steps, summary.filter(Boolean).join(" · ")));
            }
            phases.push({ name: section.name, hint: section.hint, groups });
        }
        return { name: cardData.name, phases };
    }

    const cardioTypes = [
        { sport: 37, title: "Бег", labels: ["бег"] },
        { sport: 13, title: "Велосипед", labels: ["вело", "велосипед"] },
    ];
    const strengthSelection = "50/2";

    function showExport(card, strength, plan, selection, heavy) {
        const panel = document.createElement("dialog");
        panel.dataset.appleWatch = "";
        panel.setAttribute("aria-label", "Экспорт на Apple Watch");
        panel.style.cssText = "max-width:min(34rem,90vw);max-height:80vh;overflow:auto;padding:1.25rem;border:1px solid #999;border-radius:12px;color:CanvasText;background:Canvas;font:inherit";
        function add(tag, text, parent = panel) {
            const el = document.createElement(tag);
            el.textContent = text;
            parent.append(el);
            return el;
        }
        add("strong", plan.name);
        if (strength?.ramp) {
            const settings = add("details", "");
            settings.style.marginBlock = "0.65rem";
            add("summary", "Разминочные подходы перед тяжёлыми упражнениями", settings);
            add("p", strength.ramp.instruction + " Отметьте упражнения для отдельных шагов на часах. При пустом списке останется общая подсказка.", settings);
            for (const group of strength.groups) {
                for (const ex of group.exercises) {
                    const choice = add("label", "", settings);
                    choice.style.display = "block";
                    const checkbox = add("input", "", choice);
                    checkbox.type = "checkbox";
                    choice.append(" " + ex.name);
                    checkbox.onchange = () => {
                        if (checkbox.checked) heavy.add(ex);
                        else heavy.delete(ex);
                        plan = strengthPlan(strength, heavy);
                        renderPreview();
                    };
                }
            }
        }
        const preview = add("div", "");
        function renderPreview() {
            preview.replaceChildren();
            for (const phase of plan.phases) {
                add("p", phase.name, preview).style.fontWeight = "bold";
                if (phase.hint) add("div", phase.hint, preview);
                for (const group of phase.groups) {
                    if (group.summary) { add("div", group.summary, preview); continue; }
                    const parts = group.steps.map(({ goal, hr, note }) => {
                        const value = goal.unit === "m" ? goal.value + " м"
                            : Math.floor(goal.value / 60) + ":" + String(goal.value % 60).padStart(2, "0");
                        return [value, hr ? hr.join("–") + " уд/мин" : "без цели по пульсу", note].filter(Boolean).join(" · ");
                    });
                    add("div", group.repeat > 1 ? group.repeat + " × (" + parts.join(" / ") + ")" : parts.join(" / "), preview);
                }
            }
        }
        renderPreview();
        let select;
        if (strength) {
            add("p", "Традиционная силовая. Подходы на повторения завершайте вручную. Часы отсчитают удержания и заданный отдых между подходами упражнения.");
        } else {
            const label = add("label", "Тренировка на часах ");
            label.style.cssText = "display:block;margin:1rem 0";
            select = add("select", "", label);
            select.add(new Option("Выберите вид", ""));
            for (const { sport, title } of cardioTypes) {
                for (const [place, suffix] of [[1, ""], [3, " на улице"], [2, " в помещении"]]) {
                    select.add(new Option(title + suffix, sport + "/" + place));
                }
            }
            select.value = selection;
        }
        const save = add("button", "Скачать .workout");
        save.type = "button";
        save.dataset.appleWatchSave = "";
        if (select) {
            save.disabled = !select.value;
            select.onchange = () => { save.disabled = !select.value; };
        }
        const close = add("button", "Закрыть");
        close.type = "button";
        close.style.marginLeft = "0.5rem";
        close.onclick = () => panel.close();
        panel.onclose = () => panel.remove();
        save.onclick = async () => {
            save.disabled = true;
            try {
                await exportFile(plan, select?.value ?? strengthSelection);
                panel.close();
            } catch (error) {
                window.alert(error.message);
                save.disabled = false;
            }
        };
        card.append(panel);
        panel.showModal();
    }

    const tabs = card => [...card.querySelectorAll('[role="tab"]')];
    const pulseTab = card => tabs(card).find(tab => textOf(tab) === "Пульс");
    async function openExport(card, immediate = false) {
        try {
            const existing = card?.querySelector("dialog[data-apple-watch]");
            if (existing) {
                const save = existing.querySelector("[data-apple-watch-save]");
                if (immediate && save && !save.disabled) save.click();
                else existing.focus();
                return;
            }
            const heavy = new Set();
            let strength = null;
            let plan;
            let selection;
            if (card?.querySelector('[data-testid="leveled-strength-workout"]')) {
                const warmup = card.querySelector('[data-testid="strength-warmup"]');
                const collapsed = warmup?.querySelector('button[aria-expanded="false"]');
                if (collapsed && !warmup.querySelector('[data-testid="strength-warmup-body"]')) {
                    collapsed.click();
                    for (let i = 0; i < 20 && !warmup.querySelector('[data-testid="strength-warmup-body"]'); i++) {
                        await new Promise(resolve => setTimeout(resolve, 50));
                    }
                }
                strength = readStrengthCard(card);
                plan = strengthPlan(strength, heavy);
                selection = strengthSelection;
            } else {
                const pulse = card && pulseTab(card);
                if (!pulse) fail("Откройте в календаре силовую тренировку с упражнениями или карточку с вкладкой «Пульс».");
                if (pulse.getAttribute("aria-selected") !== "true") {
                    pulse.click();
                    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                }
                if (pulse.getAttribute("aria-selected") !== "true") fail("Выберите вкладку «Пульс» и повторите экспорт.");
                plan = readPlan(card);
                const knownSport = calendarSport(card);
                const type = cardioTypes.find(({ labels }) => labels.includes(knownSport));
                selection = type ? type.sport + "/1" : "";
            }
            if (immediate && selection) await exportFile(plan, selection);
            else showExport(card, strength, plan, selection, heavy);
        } catch (error) { window.alert(error.message); }
    }
    const currentCard = () => [...document.querySelectorAll('[role="dialog"]')].find(card => card.querySelector('[data-testid="reschedule-trigger"]'));
    if (fromBookmark) {
        return openExport(currentCard(), fromBookmark === true);
    }
    function attach() {
        const card = currentCard();
        if (!card || card.querySelector("[data-trisystems-watch]")) return;
        if (!card.querySelector('[data-testid="leveled-strength-workout"]') && !pulseTab(card)) return;
        const header = card.querySelector('[id="alert-dialog-modal-title"]');
        if (!header) return;
        const button = document.createElement("button");
        button.type = "button";
        button.dataset.trisystemsWatch = "";
        button.textContent = "Apple Watch";
        button.title = "Скачать план тренировки для Apple Watch";
        button.onclick = () => openExport(card);
        header.append(button);
    }
    attach();
    new MutationObserver(attach).observe(document.body, { childList: true, subtree: true });
}

if (typeof location !== "undefined" && location.origin === "https://app.trisystems.ru") triSystemsAppleWatch();
